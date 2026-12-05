# Removes a video's files: first the index, so the edge stops serving it, then everything
# under its prefix. Safe to run more than once.
class DeleteVideoJob < ApplicationJob
  queue_as :maintenance
  retry_on StandardError, wait: :polynomially_longer, attempts: 10

  # A worker learns at its next heartbeat that its item is gone. Until then it uploads.
  SETTLE = 2.minutes

  def perform(video_id, external_ref, working)
    video = Video.find(video_id)
    return unless video.status == "deleting"

    Playback::Index.delete(video)
    MediaEngine::Storage.default.delete_prefix(video.output_prefix)
    return self.class.set(wait: SETTLE).perform_later(video_id, external_ref, false) if working

    video.transaction do
      video.transition_to!(:deleted)
      Webhooks::Emit.call("video.deleted", video.current_run, external_ref: external_ref)
    end
  end
end
