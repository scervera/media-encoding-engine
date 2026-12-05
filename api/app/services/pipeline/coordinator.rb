module Pipeline
  # Owns a run's work items: starts runs, hands items to workers under leases,
  # and moves the run and video forward as items complete or fail.
  #
  # Stages:
  #   fetch  (worker) downloads the source and probes it; the API then builds the plan
  #   encode (worker) one per rung; uploads segments as written, the rung playlist last
  #   assets (worker) poster and thumbnail sprite
  #   frame  (worker) one frame a viewer asked for, at any time after publishing
  #   audio, transcribe (worker) listening copy and transcript, when requested
  #   publish (control job) writes the master playlist; first rung => playable, all => ready
  #   finalize (control job) closes the run once nothing is left to do
  class Coordinator
    LEASE_DURATION = 120.seconds
    # A claim response can be lost: the worker restarted while its long poll was
    # still running on the server, which cannot tell that the client has gone.
    # The first lease is short, and the worker's immediate first heartbeat
    # (the acknowledgement) extends it to LEASE_DURATION.
    ACK_WINDOW = 20.seconds
    MAX_BACKOFF = 15.minutes
    # The failure code a stopping worker reports for the item it hands back.
    WORKER_SHUTDOWN = "worker_shutdown"
    # A worker without the scratch disk for an item reports this.
    DISK_PRESSURE = "disk_pressure"
    # Scratch a source needs: the source, its decoded audio and the segments being
    # written. The agent checks the same factor before downloading.
    SCRATCH_FACTOR = 3
    # Stages that work from the source file (a frame works from a rendition).
    SOURCE_STAGES = %w[encode assets audio transcribe].freeze

    # Retries from the spec's stage table (max attempts = retries + 1).
    STAGE_POLICY = {
      "fetch" => { max_attempts: 4, priority: 5 },
      "encode" => { max_attempts: 3, priority: 20 },
      "assets" => { max_attempts: 3, priority: 30 },
      "audio" => { max_attempts: 3, priority: 30 },
      "transcribe" => { max_attempts: 3, priority: 30 },
      "frame" => { max_attempts: 2, priority: 1 }
    }.freeze
    # Copying a rung takes seconds, so it goes before even the first encoded one.
    REMUX_PRIORITY = 9
    FIRST_RUNG_PRIORITY = 10
    # A video plays without these, so their failure does not fail the run.
    OPTIONAL_STAGES = %w[assets audio transcribe frame].freeze

    # A failed run with one of these codes resumes after PATCH with a fresh source URL.
    RESUMABLE_ERRORS = %w[source_expired source_unreachable].freeze

    class LeaseLost < StandardError; end

    class << self
      def start_run!(video, features:, kind: "initial")
        ProcessingRun.transaction do
          run = video.processing_runs.create!(
            tenant: video.tenant, kind: kind, status: "running", started_at: Time.current,
            features: features, transcript_status: features["transcript"] ? "pending" : "not_requested"
          )
          video.update!(current_run: run)
          # The worker enforces the size cap while streaming, before the probe.
          create_item!(run, "fetch", payload: {
            "timeout_seconds" => 30.minutes.to_i,
            "max_source_bytes" => video.tenant.effective_config["max_source_bytes"].to_i,
            "find_segment_cuts" => video.tenant.effective_config["remux_fast_path"] == true
          })
          run
        end
      end

      # Hands the best eligible item to the worker, or returns nil. Workers say which
      # stages they want; without that, any will do. A worker that reports its free
      # scratch disk only gets items that fit.
      def claim(worker, capability_names, stages: nil, free_disk_bytes: nil)
        release_unacknowledged!
        WorkItem.transaction do
          claimable = stages ? WorkItem.claimable.where(stage: stages) : WorkItem.claimable
          claimable = claimable.where(min_scratch_bytes: ..free_disk_bytes.to_i) if free_disk_bytes.to_i.positive?
          item = claimable
            .where("requires <@ ?::jsonb", capability_names.to_json)
            .order(:priority, :id)
            .lock("FOR UPDATE SKIP LOCKED")
            .first
          next nil unless item

          item.update!(
            status: "leased", lease_owner: worker, lease_token: SecureRandom.hex(16),
            lease_expires_at: ACK_WINDOW.from_now, acknowledged_at: nil, attempts: item.attempts + 1
          )
          stage_run_for(item).update!(status: "running", attempts: item.attempts, started_at: Time.current, error: nil)
          item.run.update!(transcript_status: "running") if item.stage == "transcribe"
          item
        end
      end

      def heartbeat!(item, lease_token, progress: nil)
        item.with_lock do
          verify_lease!(item, lease_token)
          item.update!(lease_expires_at: LEASE_DURATION.from_now, acknowledged_at: item.acknowledged_at || Time.current)
          stage_run_for(item).update!(progress: progress.to_f.clamp(0, 100)) if progress
        end
      end

      def complete!(item, lease_token, result)
        item.with_lock do
          return :already_completed if item.status == "completed" && item.lease_token == lease_token

          verify_lease!(item, lease_token)
          item.update!(status: "completed", result: result, lease_expires_at: nil)
        end
        stage_run_for(item).update!(
          status: "succeeded", progress: 100, finished_at: Time.current, metrics: result["metrics"] || {}
        )
        Stages.handle_completion(item, result)
        release_unblocked!(item.run)
        :completed
      end

      def fail!(item, lease_token, error_code:, message: nil, retryable: false)
        MediaEngine::Deadlock.retrying do # two items of one run can fail together
          item.with_lock do
            verify_lease!(item, lease_token)
            if error_code == WORKER_SHUTDOWN
              release_for_shutdown!(item)
            elsif error_code == DISK_PRESSURE && (free = item.lease_owner&.capabilities&.dig("free_disk_bytes").to_i).positive?
              release_for_bigger_disk!(item, free)
            else
              record_failure!(item, error_code, message, retryable)
            end
          end
        end
      end

      # Sweeper: leases whose worker stopped heartbeating become available again.
      # An acknowledged lease counts as a failed attempt; an unacknowledged one
      # never ran and goes straight back to the queue.
      def expire_leases!
        expired_leases.find_each do |item|
          item.with_lock do
            next unless item.status == "leased" && item.lease_expires_at < Time.current

            if item.acknowledged_at
              record_failure!(item, "lease_expired", "worker stopped sending heartbeats", true)
            else
              requeue_unacknowledged!(item)
            end
          end
        end
      end

      # Cheap enough to run on every claim (partial index on leased items).
      def release_unacknowledged!
        expired_leases.where(acknowledged_at: nil).find_each do |item|
          item.with_lock do
            next unless item.status == "leased" && item.acknowledged_at.nil? && item.lease_expires_at < Time.current

            requeue_unacknowledged!(item)
          end
        end
      end

      def expired_leases
        WorkItem.where(status: "leased").where("lease_expires_at < ?", Time.current)
      end

      # A worker that is stopping (deploy, restart, scale-down) hands its item
      # back. Nothing went wrong with the item, so it is offered again at once
      # and the attempt is not counted.
      def release_for_shutdown!(item)
        item.update!(status: "available", attempts: [ item.attempts - 1, 0 ].max, available_at: nil,
                     lease_owner: nil, lease_token: nil, lease_expires_at: nil, acknowledged_at: nil)
        stage_run_for(item).update!(status: "pending", attempts: item.attempts, started_at: nil, progress: 0)
        Rails.logger.info({ event: "work_item.released", work_item_id: item.id, stage: item.stage,
                            run_id: item.run.public_id, reason: WORKER_SHUTDOWN }.to_json)
      end

      # The worker could not fit the item on its scratch disk. Ask for more than it
      # had, so a worker with a larger disk (the Mac) takes it; the attempt is not
      # counted. If no worker has that much, the item waits and the queue_age alert
      # fires.
      def release_for_bigger_disk!(item, free)
        item.update!(status: "available", attempts: [ item.attempts - 1, 0 ].max, available_at: nil,
                     lease_owner: nil, lease_token: nil, lease_expires_at: nil, acknowledged_at: nil,
                     min_scratch_bytes: [ item.min_scratch_bytes, free + 1 ].max, last_error_code: DISK_PRESSURE)
        stage_run_for(item).update!(status: "pending", attempts: item.attempts, started_at: nil, progress: 0)
        Rails.logger.warn({ event: "work_item.needs_bigger_disk", work_item_id: item.id, stage: item.stage,
                            run_id: item.run.public_id, min_scratch_bytes: item.min_scratch_bytes }.to_json)
      end

      def requeue_unacknowledged!(item)
        item.update!(status: "available", attempts: [ item.attempts - 1, 0 ].max, available_at: nil,
                     lease_owner: nil, lease_token: nil, lease_expires_at: nil)
        stage_run_for(item).update!(status: "pending", attempts: item.attempts, started_at: nil)
        Rails.logger.warn({ event: "work_item.unacknowledged", work_item_id: item.id, stage: item.stage,
                            run_id: item.run.public_id }.to_json)
      end

      def fail_run!(run, error_code, message = nil)
        ProcessingRun.transaction do
          run.lock!
          return if run.status == "failed"

          run.update!(status: "failed", error_code: error_code, finished_at: Time.current)
          run.update!(transcript_status: "failed") if run.transcript_status.in?(%w[pending running])
          run.work_items.where(status: %w[blocked available leased]).update_all(status: "canceled", updated_at: Time.current)
          video = run.video
          if video.current_run_id == run.id && video.can_transition_to?("failed")
            video.transition_to!(:failed, error_code: error_code)
            Webhooks::Emit.call("video.failed", run, error_code: error_code)
          end
        end
        Rails.logger.warn({ event: "run.failed", run_id: run.public_id, video_id: run.video.public_id,
                            error_code: error_code, message: message }.to_json)
      end

      # After PATCH with a fresh source URL: retry the failed run from where it stopped.
      def resume!(video)
        run = video.current_run
        return false unless video.status == "failed" && run && RESUMABLE_ERRORS.include?(run.error_code)

        ProcessingRun.transaction do
          run.work_items.where(status: %w[failed canceled]).find_each do |item|
            item.update!(status: item.depends_on.empty? ? "available" : "blocked", attempts: 0,
                         available_at: nil, lease_owner: nil, lease_token: nil, last_error_code: nil, last_error: nil)
          end
          run.update!(status: "running", error_code: nil, finished_at: nil)
          run.update!(transcript_status: "pending") if run.transcript_status == "failed"
          video.transition_to!(:processing, error_code: nil)
        end
        true
      end

      def create_item!(run, stage, rung: "", payload: {}, requires: [], depends_on: [], priority: nil)
        policy = STAGE_POLICY.fetch(stage)
        scratch = SOURCE_STAGES.include?(stage) ? run.source_bytes.to_i * SCRATCH_FACTOR : 0
        item = run.work_items.create!(
          tenant: run.tenant, stage: stage, rung: rung, payload: payload, requires: requires, min_scratch_bytes: scratch,
          depends_on: depends_on, priority: priority || policy[:priority], max_attempts: policy[:max_attempts],
          status: depends_on.empty? ? "available" : "blocked"
        )
        stage_run_for(item)
        item
      end

      def stage_run_for(item)
        StageRun.find_or_create_by!(tenant: item.tenant, run: item.run, stage: item.stage, rung: item.rung)
      end

      private

      def verify_lease!(item, lease_token)
        valid = item.status == "leased" && item.lease_token.present? &&
          ActiveSupport::SecurityUtils.secure_compare(item.lease_token, lease_token.to_s) &&
          item.lease_expires_at&.future?
        raise LeaseLost, "lease is no longer held" unless valid
      end

      def record_failure!(item, error_code, message, retryable)
        attributes = { lease_owner_id: nil, lease_token: nil, lease_expires_at: nil,
                       last_error_code: error_code, last_error: message.to_s.truncate(2000) }
        if retryable && item.attempts < item.max_attempts
          backoff = [ (2**(item.attempts - 1)) * 30.seconds, MAX_BACKOFF ].min
          item.update!(attributes.merge(status: "available", available_at: backoff.from_now))
          stage_run_for(item).update!(status: "pending", error: "#{error_code}: #{message}".truncate(2000))
        else
          item.update!(attributes.merge(status: "failed"))
          stage_run_for(item).update!(status: "failed", finished_at: Time.current, error: "#{error_code}: #{message}".truncate(2000))
          Stages.transcript_failed(item.run, error_code) if item.stage == "transcribe"
          if OPTIONAL_STAGES.include?(item.stage)
            FinalizeRunJob.perform_later(item.run_id)
          else
            fail_run!(item.run, error_code, message)
          end
        end
      end

      def release_unblocked!(run)
        completed = run.work_items.where(status: "completed").pluck(:id).to_set
        run.work_items.where(status: "blocked").find_each do |item|
          item.update!(status: "available") if item.depends_on.all? { |id| completed.include?(id) }
        end
      end
    end
  end
end
