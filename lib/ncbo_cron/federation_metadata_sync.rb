require 'logger'

module NcboCron
  module Models
    class FederationMetadataSync
      def run(logger: Logger.new($stdout))
        counts = {synced: 0, skipped: 0, failed: 0}
        # The nightly flag only schedules the job; the sync itself needs the library setting (#850).
        unless LinkedData::Services::Federation.enabled?
          logger.warn('Federation metadata sync: off (LinkedData enable_metadata_sync is false), nothing read or synced')
          logger.flush
          return counts
        end
        LinkedData::Models::Ontology.where.include(:acronym, :administeredBy).all.each do |ontology|
          begin
            submission = ontology.latest_submission(status: :any)
            context = submission && LinkedData::Services::Federation::Context.new(submission)
            unless context&.managed?
              counts[:skipped] += 1
              next
            end
            result = context.run(actor: ontology.administeredBy.first,
              queue: ->(record) { OntologySubmissionParser.new.queue_submission(record, {all: true}) })
            counts[result.success? ? :synced : :failed] += 1
            code = result.error_code
            safe = LinkedData::Services::Federation::Context::SAFE_ERRORS.include?(code) ? code : :sync_failed
            logger.warn("Federation metadata sync: #{label(ontology, submission)} #{safe}") unless result.success?
            unless result.cleared_fields.to_h.empty?
              logger.info("Federation metadata sync: #{label(ontology, submission)} cleared #{result.cleared_log}")
            end
          rescue StandardError
            counts[:failed] += 1
            logger.warn("Federation metadata sync: #{label(ontology, submission)} sync_unavailable")
          end
        end
        logger.info("Federation metadata sync: #{counts}")
        logger.flush # The scheduler exits forked workers with exit!, bypassing IO flushing.
        counts
      end

      private

      # Acronym and submission number only: never the pointer, source URL or credentials.
      def label(ontology, submission)
        acronym = ontology.acronym.to_s rescue ''
        acronym = 'unknown' unless acronym.match?(/\A[A-Za-z0-9_.-]+\z/)
        id = submission.submissionId rescue nil
        id.to_s.match?(/\A[0-9]+\z/) ? "#{acronym}/#{id}" : acronym
      end
    end
  end
end
