require 'minitest/autorun'
require 'minitest/mock'
require 'ontologies_linked_data'
require 'ostruct'
require 'stringio'
require 'tempfile'
require_relative '../lib/ncbo_cron/federation_metadata_sync'
require_relative '../lib/ncbo_cron/config'
require_relative '../lib/ncbo_cron/ontology_pull'

class TestFederationMetadataJob < Minitest::Test
  Federation = LinkedData::Services::Federation

  def setup
    @sync_setting = LinkedData.settings.enable_metadata_sync
    LinkedData.settings.enable_metadata_sync = true
  end

  def teardown
    LinkedData.settings.enable_metadata_sync = @sync_setting
  end

  def test_job_reads_nothing_unless_the_library_sync_is_on
    LinkedData.settings.enable_metadata_sync = false
    output = StringIO.new
    Federation::Context.stub(:new, ->(*) { raise 'Context built while the sync is off' }) do
      LinkedData::Models::Ontology.stub(:where, ->(*) { raise 'ontologies read while the sync is off' }) do
        counts = NcboCron::Models::FederationMetadataSync.new.run(logger: Logger.new(output))
        assert_equal({synced: 0, skipped: 0, failed: 0}, counts)
      end
    end
    assert_equal 1, output.string.scan(/enable_metadata_sync is false/).size
  end

  def test_failures_are_isolated_and_empty_or_local_records_are_skipped
    runs = []
    contexts = {
      first: OpenStruct.new(managed?: true, success?: false, error_code: :source_unavailable),
      local: OpenStruct.new(managed?: false),
      last: OpenStruct.new(managed?: true, success?: true)
    }
    contexts.each do |name, context|
      context.define_singleton_method(:run) { |**_| runs << name; self }
    end
    ontologies = [:first, nil, :local, :last].map do |name|
      ontology = OpenStruct.new(administeredBy: [:local_owner], acronym: name.to_s.upcase)
      ontology.define_singleton_method(:latest_submission) { |**_| name }
      ontology
    end
    query = Object.new
    query.define_singleton_method(:include) { |*_| self }
    query.define_singleton_method(:all) { ontologies }
    output = StringIO.new
    Federation::Context.stub(:new, ->(sub) { contexts.fetch(sub) }) do
      LinkedData::Models::Ontology.stub(:where, query) do
        result = NcboCron::Models::FederationMetadataSync.new.run(logger: Logger.new(output))
        assert_equal({synced: 1, skipped: 2, failed: 1}, result)
      end
    end
    assert_equal [:first, :last], runs
    assert_match(/Federation metadata sync: FIRST source_unavailable/, output.string)
  end

  def test_unexpected_failure_names_the_ontology_and_submission
    submission = OpenStruct.new(submissionId: 3)
    ontology = OpenStruct.new(administeredBy: [:local_owner], acronym: 'FED')
    ontology.define_singleton_method(:latest_submission) { |**_| submission }
    query = Object.new
    query.define_singleton_method(:include) { |*_| self }
    query.define_singleton_method(:all) { [ontology] }
    output = StringIO.new
    Federation::Context.stub(:new, ->(_) { raise 'boom https://secret.example.org?apikey=x' }) do
      LinkedData::Models::Ontology.stub(:where, query) do
        NcboCron::Models::FederationMetadataSync.new.run(logger: Logger.new(output))
      end
    end
    assert_match(%r{Federation metadata sync: FED/3 sync_unavailable}, output.string)
    refute_match(/secret|apikey|boom/, output.string)
  end

  def test_cleared_local_values_are_logged_for_canonical_curators
    submission = OpenStruct.new(submissionId: 3)
    ontology = OpenStruct.new(administeredBy: [:local_owner], acronym: 'FED')
    ontology.define_singleton_method(:latest_submission) { |**_| submission }
    context = OpenStruct.new(managed?: true, success?: true, cleared_fields: {abstract: 'Old'}, cleared_log: 'abstract=Old')
    context.define_singleton_method(:run) { |**_| self }
    query = Object.new
    query.define_singleton_method(:include) { |*_| self }
    query.define_singleton_method(:all) { [ontology] }
    output = StringIO.new
    Federation::Context.stub(:new, ->(_) { context }) do
      LinkedData::Models::Ontology.stub(:where, query) do
        NcboCron::Models::FederationMetadataSync.new.run(logger: Logger.new(output))
      end
    end
    assert_match(%r{Federation metadata sync: FED/3 cleared abstract=Old}, output.string)
  end

  def test_job_is_opt_in_with_independent_daily_schedule
    NcboCron.config
    assert_equal false, NcboCron.settings.enable_federation_metadata_sync
    assert_equal NcboCron.settings.pull_schedule, NcboCron.settings.federation_metadata_sync_schedule
  end

  def test_completed_job_flushes_its_log_before_scheduler_exit
    query = Object.new
    query.define_singleton_method(:include) { |*_| self }
    query.define_singleton_method(:all) { [] }
    Tempfile.create('federation-metadata-log') do |file|
      pid = fork do
        LinkedData::Models::Ontology.stub(:where, query) do
          NcboCron::Models::FederationMetadataSync.new.run(logger: Logger.new(file))
        end
        exit! 0
      end
      _, status = Process.wait2(pid)
      assert status.success?
      file.rewind
      assert_match(/Federation metadata sync:.*synced.*0/, file.read)
    end
  end

  def test_disabled_logger_can_complete_a_job
    query = OpenStruct.new(all: [])
    query.define_singleton_method(:include) { |*_| self }
    LinkedData::Models::Ontology.stub(:where, query) do
      counts = NcboCron::Models::FederationMetadataSync.new.run(logger: Logger.new(File::NULL))
      assert_equal({synced: 0, skipped: 0, failed: 0}, counts)
    end
  end

  def test_normal_file_pull_keeps_confirmation_but_not_success_provenance
    previous = OpenStruct.new(description: 'Existing metadata', metadataSyncedAt: DateTime.now,
      metadataSyncSource: 'https://canonical.example.org/submissions/3', metadataSyncError: 'old_error',
      metadataSyncRevision: 'old_revision', metadataSyncApprovedSource: 'https://canonical.example.org/submissions/3')
    fields = [:description] + Federation::MetadataSync::PROVENANCE_FIELDS
    previous.define_singleton_method(:loaded_attributes) { fields }
    previous.define_singleton_method(:bring_remaining) { self }
    ontology = OpenStruct.new(acronym: 'FED', next_submission_id: 4)
    created = OpenStruct.new(parsable?: false)
    created.define_singleton_method(:parsable?) { |**_| false }
    logger = Logger.new(StringIO.new)
    logger.define_singleton_method(:flush) {}
    LinkedData::Models::OntologySubmission.stub(:new, created) do
      LinkedData::Models::OntologySubmission.stub(:copy_file_repository, '/tmp/federation-850-no-file') do
        NcboCron::Models::OntologyPull.new.create_submission(ontology, previous, nil, 'file.owl', logger)
      end
    end
    assert_equal 'Existing metadata', created.description
    assert_equal 4, created.submissionId
    assert_equal 'https://canonical.example.org/submissions/3', created.metadataSyncApprovedSource
    (Federation::MetadataSync::PROVENANCE_FIELDS - [:metadataSyncApprovedSource]).each { |field| assert_nil created.public_send(field) }
  end
end
