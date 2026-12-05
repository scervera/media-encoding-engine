# Recurring: removes what is no longer needed.
class CleanupJob < ApplicationJob
  queue_as :maintenance

  TOMBSTONE_AGE = 30.days
  DELIVERY_AGE = 30.days

  def perform
    purge_superseded_runs
    purge_tombstones
    IdempotencyKey.where(created_at: ..IdempotencyKey::TTL.ago).delete_all
    WebhookDelivery.where(created_at: ..DELIVERY_AGE.ago).where.not(status: "pending").delete_all
  end

  private

  # Files of runs that viewers have not been sent to for a while. URLs to them keep
  # working until then.
  def purge_superseded_runs
    runs = ProcessingRun.joins(:video).where(purged_at: nil).where.not(finished_at: nil)
      .where.not(videos: { status: %w[deleting deleted] }).where("videos.current_run_id <> processing_runs.id")
    runs.find_each do |run|
      served = Playback::Index.run_for(run.video)
      next if served == run

      superseded_at = [ run.finished_at, served&.ready_at || served&.first_playable_at ].compact.max
      next if superseded_at > run.tenant.effective_config["superseded_run_retention_days"].to_i.days.ago

      MediaEngine::Storage.default.delete_prefix(run.output_prefix)
      run.update!(purged_at: Time.current)
    end
  end

  def purge_tombstones
    Video.where(status: "deleted", deleted_at: ..TOMBSTONE_AGE.ago).find_each do |video|
      Video.transaction do
        UsageEvent.where(video: video).update_all(video_id: nil)
        video.update!(current_run: nil)
        video.destroy!
      end
    end
  end
end
