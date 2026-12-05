module Ops
  # The engine's health, from its own tables: the metrics the spec asks for, and
  # the alert conditions over them. OpsCheckJob logs the metrics and turns
  # failing checks into emails (Ops::Alerts).
  class Checks
    Failure = Data.define(:key, :summary)

    # Thresholds, each overridable with an environment variable of the same name.
    DEFAULTS = {
      "ALERT_WORKER_SILENT_MINUTES" => 5,
      "ALERT_QUEUE_AGE_MINUTES" => 30,
      "ALERT_LEASE_EXPIRIES_PER_HOUR" => 3,
      "ALERT_DISK_FREE_PERCENT" => 20,
      "ALERT_STORAGE_ERRORS_PER_HOUR" => 3,
      "ALERT_WEBHOOK_ERRORS_PER_HOUR" => 10,
      "ALERT_BACKUP_MAX_AGE_HOURS" => 26,
      "ALERT_REPEAT_HOURS" => 6
    }.freeze

    def self.setting(name)
      Integer(ENV.fetch(name, DEFAULTS.fetch(name)))
    end

    def initialize(now: Time.current)
      @now = now
    end

    # Everything the spec lists that the API can see, as one log-friendly hash.
    def metrics
      {
        queue_depth: WorkItem.claimable.group(:stage).count,
        oldest_waiting_seconds: oldest_waiting&.then { |at| (@now - at).round },
        leased: WorkItem.where(status: "leased").group(:stage).count,
        failures_last_hour: recent_items.where.not(last_error_code: nil).group(:last_error_code).count,
        lease_expiries_last_hour: lease_expiries,
        runs_last_day: run_timings,
        webhooks_last_hour: webhook_counts,
        workers: Worker.enabled.order(:name).map { |worker| worker_metrics(worker) },
        last_backup_at: DatabaseBackup.succeeded.maximum(:finished_at)&.utc&.iso8601
      }
    end

    # The checks that fail right now, keyed so an alert can be followed over time.
    def failures
      [
        *silent_workers,
        queue_age,
        lease_expiry_spike,
        *low_disk,
        storage_errors,
        webhook_errors,
        stale_backup,
        restore_check
      ].compact
    end

    private

    def setting(name) = self.class.setting(name)

    def oldest_waiting
      # An item waits from when it became claimable: its retry time, or when it was
      # unblocked (its last update).
      WorkItem.claimable.minimum(Arel.sql("COALESCE(available_at, updated_at)"))
    end

    def recent_items
      WorkItem.where(updated_at: (@now - 1.hour)..)
    end

    def lease_expiries
      recent_items.where(last_error_code: "lease_expired").count
    end

    def run_timings
      runs = ProcessingRun.where(finished_at: (@now - 1.day)..).where.not(ready_at: nil)
      first_playable = runs.where.not(first_playable_at: nil)
                           .average(Arel.sql("EXTRACT(EPOCH FROM first_playable_at - started_at)"))
      ready = runs.average(Arel.sql("EXTRACT(EPOCH FROM ready_at - started_at)"))
      { count: runs.count, avg_first_playable_seconds: first_playable&.round, avg_ready_seconds: ready&.round }
    end

    def webhook_counts
      recent = WebhookDelivery.where(updated_at: (@now - 1.hour)..).where("attempts > 0")
      { delivered: recent.where(status: "delivered").count, failing: failing_webhooks(recent).count }
    end

    def failing_webhooks(scope)
      scope.where.not(status: "delivered")
    end

    def worker_metrics(worker)
      caps = worker.capabilities
      {
        name: worker.name, kind: worker.kind,
        seen_seconds_ago: worker.last_seen_at&.then { |at| (@now - at).round },
        disk_free_percent: disk_free_percent(caps)
      }
    end

    def disk_free_percent(caps)
      free, total = caps["free_disk_bytes"].to_i, caps["total_disk_bytes"].to_i
      (100.0 * free / total).round(1) if total.positive?
    end

    # Workers that have run before and stopped checking in. A worker that never
    # checked in (just issued) is not missed yet.
    def silent_workers
      limit = setting("ALERT_WORKER_SILENT_MINUTES").minutes
      Worker.enabled.where.not(kind: "burst").where(last_seen_at: ...(@now - limit)).order(:name).map do |worker|
        Failure.new("worker_silent:#{worker.name}",
                    "Worker #{worker.name} (#{worker.kind}) has not checked in since " \
                    "#{worker.last_seen_at.utc.iso8601}, #{ago(worker.last_seen_at)}.")
      end
    end

    def queue_age
      at = oldest_waiting
      return unless at && @now - at > setting("ALERT_QUEUE_AGE_MINUTES").minutes

      depth = WorkItem.claimable.group(:stage).count.map { |stage, n| "#{n} #{stage}" }.join(", ")
      Failure.new("queue_age", "The oldest waiting work item has waited #{ago(at)}. Waiting: #{depth}.")
    end

    def lease_expiry_spike
      count = lease_expiries
      return if count < setting("ALERT_LEASE_EXPIRIES_PER_HOUR")

      Failure.new("lease_expiries", "#{count} work items lost their worker in the last hour " \
                                    "(no heartbeat). A worker may be crashing or overloaded.")
    end

    def low_disk
      limit = setting("ALERT_DISK_FREE_PERCENT")
      Worker.enabled.where(last_seen_at: (@now - 15.minutes)..).order(:name).filter_map do |worker|
        percent = disk_free_percent(worker.capabilities)
        next unless percent && percent < limit

        Failure.new("disk:#{worker.name}", "Worker #{worker.name} has #{percent}% scratch disk free.")
      end
    end

    def storage_errors
      count = recent_items.where(last_error_code: "upload_failed").count
      return if count < setting("ALERT_STORAGE_ERRORS_PER_HOUR")

      Failure.new("storage_errors", "#{count} work items failed to upload to the bucket in the last hour.")
    end

    def webhook_errors
      failing = failing_webhooks(WebhookDelivery.where(updated_at: (@now - 1.hour)..).where("attempts > 0"))
      count = failing.count
      return if count < setting("ALERT_WEBHOOK_ERRORS_PER_HOUR")

      codes = failing.group(:last_response_code).count.map { |code, n| "#{n}× #{code || 'no answer'}" }.join(", ")
      Failure.new("webhook_errors", "#{count} webhook deliveries are failing (#{codes}).")
    end

    def stale_backup
      return unless Ops::Backup.configured?

      last = DatabaseBackup.succeeded.maximum(:finished_at)
      return if last && @now - last < setting("ALERT_BACKUP_MAX_AGE_HOURS").hours

      failed = DatabaseBackup.where(status: "failed").order(:started_at).last
      reason = failed && (!last || failed.started_at > last) ? " The last attempt failed: #{failed.error.to_s.truncate(300)}" : ""
      Failure.new("backup", (last ? "The last database backup finished #{ago(last)}." : "No database backup has succeeded yet.") + reason)
    end

    # The weekly restore test must have run in the last 8 days, and passed.
    def restore_check
      return unless Ops::Backup.configured?

      first = DatabaseBackup.succeeded.minimum(:finished_at)
      return unless first && @now - first > 8.days # nothing to expect yet

      checked = DatabaseBackup.where.not(verified_at: nil).or(DatabaseBackup.where.not(verify_error: nil))
                              .order(:updated_at).last
      if checked&.verify_error
        Failure.new("backup_restore", "The last restore test failed: #{checked.verify_error.truncate(300)}")
      elsif checked.nil? || checked.verified_at < @now - 8.days
        Failure.new("backup_restore", "No backup has passed the restore test in the last 8 days.")
      end
    end

    def ago(time)
      minutes = ((@now - time) / 60).round
      minutes < 120 ? "#{minutes} minutes ago" : "#{(minutes / 60.0).round(1)} hours ago"
    end
  end
end
