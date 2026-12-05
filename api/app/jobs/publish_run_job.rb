# Rebuilds and uploads a run's master playlist. The first published rung makes
# the video playable; when every planned rung is published it becomes ready.
# Safe to run more than once.
class PublishRunJob < ApplicationJob
  queue_as :publish
  retry_on StandardError, wait: :polynomially_longer, attempts: 5

  def perform(run_id)
    run = ProcessingRun.find(run_id)
    return if run.status == "failed" || run.status == "canceled"

    run.with_lock do
      next if run.status == "canceled"

      planned = Array(run.plan["rungs"]).map { |rung| rung["name"] }
      published = run.renditions.published.where(name: planned).to_a
      next if published.empty?

      ready = published.size == planned.size
      storage = MediaEngine::Storage.default
      storage.put("#{run.output_prefix}hls/master.m3u8", Pipeline::MasterPlaylist.render(published), ready: ready)

      stage = StageRun.find_or_create_by!(tenant: run.tenant, run: run, stage: "publish", rung: "")
      stage.update!(status: ready ? "succeeded" : "running", started_at: stage.started_at || Time.current,
                    progress: (100.0 * published.size / planned.size).round(2), finished_at: (Time.current if ready))

      run.update!(ready_at: Time.current) if ready && run.ready_at.nil?
      video = run.video
      next unless video.current_run_id == run.id

      if video.status == "processing" && video.can_transition_to?("playable")
        run.update!(first_playable_at: Time.current)
        video.transition_to!(ready ? :ready : :playable)
        Webhooks::Emit.call("video.playable", run)
        Webhooks::Emit.call("video.ready", run) if ready
      elsif video.status == "playable" && ready
        video.transition_to!(:ready)
        Webhooks::Emit.call("video.ready", run)
      end
      Playback::Index.write(video)
      FinalizeRunJob.perform_later(run.id) if ready
    end
  end
end
