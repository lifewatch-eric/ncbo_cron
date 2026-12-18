require 'minitest/autorun'

unless ENV['FEDERATION_QUEUE_INTEGRATION'] == '1'
  class TestFederationQueueIntegration < Minitest::Test
    def test_requires_disposable_queue_stack
      skip 'Set FEDERATION_QUEUE_INTEGRATION=1 with the isolated API, HTTPS source and native data services'
    end
  end
else
  require 'json'
  require 'net/http'
  require 'openssl'
  require 'webrick/https'
  require 'open3'
  require 'timeout'
  require 'digest'
  require_relative '../lib/ncbo_cron'
  require ENV.fetch('FEDERATION_QUEUE_CONFIG')

  class TestFederationQueueIntegration < Minitest::Test
    Federation = LinkedData::Services::Federation
    Models = LinkedData::Models
    QUEUE = NcboCron::Models::OntologySubmissionParser::QUEUE_HOLDER
    SOURCE = 'https://canonical.queue.test:4443'.freeze
    API = 'http://federation-850-api-ut:9393'.freeze

    def setup
      assert_equal 'federation-850-virtuoso-ut', LinkedData.settings.goo_host
      assert_equal 'federation-850-redis-ut', NcboCron.settings.redis_host
      refute LinkedData.settings.enable_notifications
      [Models::Users::Role, Models::OntologyFormat, Models::OntologyType, Models::SubmissionStatus].each(&:init_enum)
      @created = []; @files = []; @sources = {}; @requests = []; @holds = {}; @writes = []
      @redis = Redis.new(host: NcboCron.settings.redis_host)
      assert_equal 0, @redis.hlen(QUEUE), 'Fixture queue must start empty'
      assert_nil Federation::WriteReservation.new.state.owner, 'A previous fixture run needs controlled cleanup'
      @owner = persist(Models::User.new(username: 'queue_' + SecureRandom.hex(5),
        email: SecureRandom.hex(5) + '@example.test', password: 'local-queue-fixture-password'))
      @catalog = Models::SemanticArtefactCatalog.where.include(:federated_portals).first
      portals = [JSON.generate(name: 'Queue source', api: SOURCE, ui: SOURCE, apikey: 'local-queue-source-fixture')]
      if @catalog
        @previous_portals = @catalog.federated_portals
        @catalog.federated_portals = portals
        @catalog.save
      else
        persist(Models::SemanticArtefactCatalog.new(acronym: 'QueueFixture', title: 'Disposable queue integration', federated_portals: portals))
      end
      @server = WEBrick::HTTPServer.new(Port: 4443, BindAddress: '0.0.0.0', SSLEnable: true,
        SSLCertificate: OpenSSL::X509::Certificate.new(File.read(ENV.fetch('SSL_CERT_FILE'))),
        SSLPrivateKey: OpenSSL::PKey::RSA.new(File.read(ENV.fetch('FEDERATION_QUEUE_TLS_KEY'))),
        AccessLog: [], Logger: WEBrick::Log.new(File::NULL, WEBrick::Log::FATAL))
      @server.mount_proc('/') { |req, res| serve_source(req, res) }
      @server_thread = Thread.new { @server.start }
      wait_until { @server.status == :Running }
      monitor_ready = false
      @monitor = Redis.new(host: NcboCron.settings.redis_host)
      @monitor_thread = Thread.new do
        @monitor.monitor do |line|
          next unless line.is_a?(String)
          monitor_ready = true
          @writes << line if line.match?(/"hset" "parseQueue"/i)
        end
      end
      wait_until { @redis.ping; monitor_ready }
      @primary = fixture('QUEUE')
    end

    def teardown
      stop_daemon
      @holds&.each_value { |hold| hold[:release] << true }
      @server&.shutdown
      @server_thread&.join(3)
      @monitor_thread&.kill
      @monitor_thread&.join(2)
      @monitor&.close
      @redis&.del(QUEUE)
      (@created || []).reverse_each do |record|
        Models::Base.instance_method(:delete).bind(record).call if record.persistent?
      end
      (@files || []).each { |path| File.delete(path) if File.exist?(path) }
      if @catalog
        @catalog.federated_portals = @previous_portals
        @catalog.save
      end
    end

    def test_manual_and_nightly_use_the_real_parser_queue
      @sources.fetch(@primary[:acronym])[:data]['description'] = 'Manual description only'
      response = manual(@primary)
      assert_equal 'synced', response.fetch('state')
      assert_equal false, response.fetch('reprocessing_queued')
      assert_equal 0, @redis.hlen(QUEUE)
      assert_equal 0, @writes.length

      @sources.fetch(@primary[:acronym])[:data]['prefLabelProperty'] = 'https://example.test/manual-label'
      response = manual(@primary)
      assert_equal true, response.fetch('reprocessing_queued')
      assert_queue_once(@primary, 1)
      drain(@primary)
      response = manual(@primary)
      assert_empty response.fetch('changed_fields')
      assert_equal false, response.fetch('reprocessing_queued')
      assert_equal 0, @redis.hlen(QUEUE)
      assert_equal 1, @writes.length

      @sources.fetch(@primary[:acronym])[:data]['prefLabelProperty'] = 'https://example.test/nightly-label'
      assert_equal({synced: 1, skipped: 0, failed: 0}, nightly)
      assert_queue_once(@primary, 2)
      drain(@primary)
      @sources.fetch(@primary[:acronym])[:data]['description'] = 'Nightly metadata with unchanged file'
      assert_equal({synced: 1, skipped: 0, failed: 0}, nightly)
      assert_equal({synced: 1, skipped: 0, failed: 0}, nightly)
      assert_equal 0, @redis.hlen(QUEUE)
      assert_equal 2, @writes.length
      assert_equal 'Nightly metadata with unchanged file', fresh(@primary).description
      assert_history_and_file(@primary)
      evidence('manual_and_nightly_queue', hset_writes: @writes.length, remaining_queue: @redis.hlen(QUEUE))
    end

    def test_nightly_isolates_failures_and_never_approves_a_submission
      down = fixture('DOWN', status: 503)
      previous_success = DateTime.iso8601('2024-02-01T00:00:00Z')
      down[:record].metadataSyncedAt = previous_success
      down[:record].save
      missing = fixture('MISSING', status: 404)
      unreviewed = fixture('REVIEW', approved: false)
      local = fixture('LOCAL', local: true)
      empty = persist(Models::Ontology.new(acronym: 'EMPTY' + SecureRandom.hex(3).upcase,
        name: 'No submission', administeredBy: [@owner], summaryOnly: true))
      @sources.fetch(@primary[:acronym])[:data]['description'] = 'Updated despite other failures'
      before = [down, missing, unreviewed].to_h { |item| [item[:acronym], fresh(item).description] }
      assert_equal({synced: 1, skipped: 2, failed: 3}, nightly)
      assert_equal 'Updated despite other failures', fresh(@primary).description
      [down, missing, unreviewed].each do |item|
        record = fresh(item)
        assert_equal before.fetch(item[:acronym]), record.description
        if item.equal?(down)
          assert_equal previous_success, record.metadataSyncedAt
        else
          assert_nil record.metadataSyncedAt
        end
        assert_history_and_file(item)
      end
      assert_equal 'source_unavailable', fresh(down).metadataSyncError
      assert_equal 'source_submission_missing', fresh(missing).metadataSyncError
      assert_nil fresh(unreviewed).metadataSyncApprovedSource
      refute(@requests.any? { |path| path.include?(unreviewed[:acronym]) })
      assert_nil fresh(local).metadataSyncedAt
      assert_nil empty.latest_submission(status: :any)
      assert_equal 0, @writes.length
      assert_equal 0, @redis.hlen(QUEUE)
      evidence('nightly_failure_isolation', synced: 1, failed: 3, skipped: 2, hset_writes: 0)
    end

    def test_manual_and_nightly_overlap_enqueue_only_the_lock_holder
      source = @sources.fetch(@primary[:acronym])
      source[:data]['prefLabelProperty'] = 'https://example.test/overlap-manual'
      hold = hold_source(@primary)
      manual_thread = Thread.new { manual(@primary) }
      Timeout.timeout(10) { hold[:entered].pop }
      assert_equal({synced: 0, skipped: 0, failed: 1}, nightly)
      assert_equal 0, @redis.hlen(QUEUE)
      hold[:release] << true
      assert_equal 'synced', Timeout.timeout(15) { manual_thread.value }.fetch('state')
      assert_queue_once(@primary, 1)
      drain(@primary)
      @holds.clear

      source[:data]['prefLabelProperty'] = 'https://example.test/overlap-nightly'
      hold = hold_source(@primary)
      nightly_thread = Thread.new { nightly }
      Timeout.timeout(10) { hold[:entered].pop }
      response = manual(@primary, expected: 409)
      assert_equal 'sync_in_progress', response.fetch('error_code')
      assert_equal 0, @redis.hlen(QUEUE)
      hold[:release] << true
      assert_equal({synced: 1, skipped: 0, failed: 0}, Timeout.timeout(15) { nightly_thread.value })
      assert_queue_once(@primary, 2)
      assert_history_and_file(@primary)
      evidence('bidirectional_overlap', hset_writes: @writes.length)
    ensure
      hold[:release] << true if hold
      manual_thread&.join(3)
      nightly_thread&.join(3)
    end

    def test_real_queue_failure_rolls_back_and_retry_dispatches_once
      assert_equal 'synced', manual(@primary).fetch('state')
      before = fresh(@primary)
      source = @sources.fetch(@primary[:acronym])
      source[:data]['prefLabelProperty'] = 'https://example.test/queue-retry'
      source[:data]['description'] = 'Only publish when queue handoff succeeds'
      port = NcboCron.settings.redis_port
      begin
        NcboCron.settings.redis_port = 1
        assert_equal({synced: 0, skipped: 0, failed: 1}, nightly)
      ensure
        NcboCron.settings.redis_port = port
      end
      stored = fresh(@primary)
      assert_equal before.description, stored.description
      assert_equal before.metadataSyncedAt, stored.metadataSyncedAt
      assert_equal before.prefLabelProperty, stored.prefLabelProperty
      assert_equal 0, @redis.hlen(QUEUE)
      assert_equal 0, @writes.length
      assert_nil Federation::WriteReservation.new.state.owner
      assert_equal({synced: 1, skipped: 0, failed: 0}, nightly)
      assert_queue_once(@primary, 1)
      assert_equal source[:data]['description'], fresh(@primary).description
      assert_history_and_file(@primary)
      evidence('real_queue_failure_and_retry', failed_dispatches: 0, retry_hset_writes: 1)
    end

    def test_real_daemon_registers_opt_in_cron_and_runs_without_file_pulls
      refute NcboCron.settings.enable_federation_metadata_sync
      assert_equal NcboCron.settings.pull_schedule, NcboCron.settings.federation_metadata_sync_schedule
      start_daemon(enabled: false)
      wait_until { !@daemon_wait.alive? }
      File.write('/tmp/federation-queue-disabled.stderr', @daemon_err.read)
      assert @daemon_wait.value.success?, 'Disabled daemon must exit without starting jobs'
      assert_nil fresh(@primary).metadataSyncedAt
      assert_empty @requests
      stop_daemon

      @sources.fetch(@primary[:acronym])[:data]['description'] = 'First accelerated nightly tick'
      start_daemon(enabled: true)
      wait_until do
        record = fresh(@primary)
        record.description == 'First accelerated nightly tick' && record.metadataSyncedAt && Federation::WriteReservation.new.state.owner.nil?
      end
      first_time = fresh(@primary).metadataSyncedAt
      refute_nil first_time
      @sources.fetch(@primary[:acronym])[:data]['description'] = 'Second accelerated nightly tick'
      wait_until do
        record = fresh(@primary)
        record.description == 'Second accelerated nightly tick' && record.metadataSyncedAt > first_time && Federation::WriteReservation.new.state.owner.nil?
      end
      stop_daemon
      assert_equal 0, @redis.hlen(QUEUE)
      assert_equal 0, @writes.length
      assert_history_and_file(@primary)
      assert(@requests.all? { |path| path == "/ontologies/#{@primary[:acronym]}" || path == "/ontologies/#{@primary[:acronym]}/latest_submission" })
      log = File.read('/tmp/federation-queue-cron.log')
      assert_match(/Federation metadata sync:.*synced.*1/, log)
      refute_match(/Starting ontology process queue check|Starting.*pull/i, log)
      evidence('real_cron_daemon', completed_ticks: 2, hset_writes: 0, file_pulls: 0)
    end

    private

    def persist(record)
      raise record.class.name + ' invalid: ' + record.errors.keys.join(',') unless record.valid?
      record.save
      @created << record
      record
    end

    def fixture(prefix, approved: true, status: 200, local: false)
      acronym = prefix + SecureRandom.hex(3).upcase
      ontology = persist(Models::Ontology.new(acronym: acronym, name: acronym,
        administeredBy: [@owner], summaryOnly: true, viewingRestriction: 'public'))
      contact = persist(Models::Contact.new(name: 'Queue fixture contact', email: SecureRandom.hex(5) + '@example.test'))
      path = '/tmp/federation-queue-' + SecureRandom.hex(5) + '.owl'
      File.write(path, '<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"/>')
      @files << path
      pointer = local ? 'https://files.example.test/ontology.owl' : "#{SOURCE}/ontologies/#{acronym}/download"
      records = [1, 3].map do |id|
        record = Models::OntologySubmission.new(ontology: ontology, submissionId: id,
          URI: RDF::URI.new('https://example.test/' + acronym),
          hasOntologyLanguage: Models::OntologyFormat.find('OWL').first,
          released: DateTime.iso8601('2024-01-01T00:00:00Z'), status: 'production',
          contact: [contact], description: 'Local fixture metadata', version: "local-#{id}",
          pullLocation: RDF::URI.new(pointer), uploadFilePath: path)
        # Approval names the canonical ontology since 2 Dec 2026 (Correspondence.expected_uri).
        record.metadataSyncApprovedSource = RDF::URI.new("#{SOURCE}/ontologies/#{acronym}") if approved && !local
        persist(record)
      end
      records.last.bring_remaining
      data = JSON.parse(LinkedData::Serializers::JSON.serialize(records.last,
        only: Federation::FieldPolicy::SYNC_FIELDS + [:submissionId, :pullLocation],
        params: {'display_links' => 'false', 'display_context' => 'false'}))
      data['pullLocation'] = 'https://files.example.test/ontology.owl'
      @sources[acronym] = {data: data, status: status}
      {acronym: acronym, ontology: ontology, record: records.last, path: path,
       checksum: Digest::SHA256.file(path).hexdigest}
    end

    def serve_source(req, res)
      res['Content-Type'] = 'application/json'
      unless req['Authorization'] == 'apikey token=local-queue-source-fixture'
        res.status = 403; res.body = '{}'
        return
      end
      @requests << req.path
      # The library follows the canonical latest submission since 2 Dec 2026 (RemoteClient#latest_submission).
      match = req.path.match(%r{\A/ontologies/([^/]+)(/latest_submission)?\z})
      source = match && @sources[match[1]]
      if source.nil?
        res.status = 404; res.body = '{}'
      elsif match[2]
        if (hold = @holds.delete(match[1]))
          hold[:entered] << true
          hold[:release].pop
        end
        res.status = source[:status]
        res.body = res.status == 200 ? JSON.generate(source[:data]) : '{}'
      else
        res.body = JSON.generate(acronym: match[1], viewingRestriction: 'public')
      end
    end

    def manual(item, expected: 200)
      uri = URI("#{API}/ontologies/#{item[:acronym]}/submissions/3/metadata_sync")
      request = Net::HTTP::Post.new(uri)
      request['Authorization'] = 'apikey token=' + @owner.apikey
      request['Accept'] = 'application/json'
      http = Net::HTTP.new(uri.host, uri.port)
      http.open_timeout = 5; http.read_timeout = 25
      response = http.request(request)
      assert_equal expected, response.code.to_i, 'Unexpected manual synchronization HTTP status'
      JSON.parse(response.body)
    end

    def nightly
      NcboCron::Models::FederationMetadataSync.new.run(logger: Logger.new(File::NULL))
    end

    def fresh(item)
      Federation::FieldPolicy.with_all_languages do
        Models::OntologySubmission.find(item[:record].id).include(Models::OntologySubmission.attributes).first
      end
    end

    def hold_source(item)
      @holds[item[:acronym]] = {entered: Queue.new, release: Queue.new}
    end

    def assert_queue_once(item, total)
      wait_until { @writes.length >= total }
      assert_equal total, @writes.length, 'Redis MONITOR detected unexpected duplicate HSET dispatches'
      assert_equal 1, @redis.hlen(QUEUE)
      queued = NcboCron::Models::OntologySubmissionParser.new.queued_items(@redis, Logger.new(File::NULL))
      assert_equal [item[:record].id.to_s], (queued.map { |entry| entry[:key] })
      assert_equal NcboCron::Models::OntologySubmissionParser::ACTIONS, queued.first[:actions]
      assert_equal false, queued.first[:actions][:remote_pull]
    end

    def drain(item)
      key = NcboCron::Helpers::OntologyHelper.get_prefixed_id(item[:record].id)
      assert_equal 1, @redis.hdel(QUEUE, key)
    end

    def assert_history_and_file(item)
      records = Models::OntologySubmission.where(ontology: item[:ontology]).include(:submissionId, :description).all
      assert_equal [1, 3], records.map(&:submissionId).sort
      assert_equal 'Local fixture metadata', records.find { |record| record.submissionId == 1 }.description
      assert_equal item[:checksum], Digest::SHA256.file(item[:path]).hexdigest
    end

    def wait_until
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 25
      until yield
        raise 'Timed out waiting for disposable integration condition' if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.05
      end
    end

    def start_daemon(enabled:)
      File.write('/tmp/federation-queue-cron.log', '')
      env = {'FEDERATION_QUEUE_NIGHTLY' => enabled ? '1' : '0', 'FEDERATION_QUEUE_SCHEDULE' => '*/2 * * * * *',
             'FEDERATION_QUEUE_ROLE' => 'cron'}
      @daemon_in, @daemon_out, @daemon_err, @daemon_wait = Open3.popen3(env, 'bundle', 'exec', 'ruby',
        File.expand_path('../bin/ncbo_cron', __dir__), pgroup: true)
      @daemon_in.close
    end

    def stop_daemon
      if @daemon_wait&.alive?
        Process.kill('TERM', -@daemon_wait.pid)
        begin
          Timeout.timeout(5) { @daemon_wait.value }
        rescue Timeout::Error
          Process.kill('KILL', -@daemon_wait.pid)
          @daemon_wait.value
        end
      end
    rescue Errno::ESRCH
      nil
    ensure
      @daemon_out&.close
      @daemon_err&.close
      @daemon_wait = nil
    end

    def evidence(scenario, metrics)
      path = ENV['FEDERATION_QUEUE_EVIDENCE']
      return unless path
      data = File.exist?(path) ? JSON.parse(File.read(path)) : []
      data << {scenario: scenario, metrics: metrics}
      File.write(path, JSON.pretty_generate(data))
    end
  end
end
