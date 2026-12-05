# Closes a run when every rung is published and no work is left: marks it succeeded
# and records usage. Enqueued by whatever might have finished last, and does nothing
# if that was not the case. Safe to run more than once.
class FinalizeRunJob < ApplicationJob
  queue_as :publish
  retry_on StandardError, wait: :polynomially_longer, attempts: 5

  def perform(run_id)
    run = ProcessingRun.find(run_id)
    run.with_lock do
      next unless run.status == "running" && finished?(run)

      now = Time.current
      run.update!(status: "succeeded", finished_at: now)
      StageRun.find_or_create_by!(tenant: run.tenant, run: run, stage: "finalize", rung: "")
        .update!(status: "succeeded", progress: 100, started_at: now, finished_at: now)
      UsageEvent.create!(tenant: run.tenant, video: run.video, kind: "encoded_media_seconds",
                         quantity: run.video.duration_seconds.to_f * run.renditions.count, occurred_at: now,
                         metadata: { run_id: run.public_id, rungs: run.renditions.pluck(:name) })
    end
  end

  private

  def finished?(run)
    planned = Array(run.plan["rungs"]).map { |rung| rung["name"] }
    planned.any? && run.renditions.published.where(name: planned).count == planned.size &&
      run.work_items.where(status: %w[blocked available leased]).none?
  end
end
