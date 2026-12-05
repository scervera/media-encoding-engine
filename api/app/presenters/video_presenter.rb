# JSON shape for a video in the native API.
class VideoPresenter
  def initialize(video)
    @video = video
  end

  def as_json(*)
    run = @video.current_run
    {
      id: @video.public_id,
      status: @video.status,
      kind: @video.kind,
      external_ref: @video.external_ref,
      visibility: @video.visibility,
      metadata: @video.metadata,
      duration_seconds: @video.duration_seconds&.to_f,
      width: @video.width,
      height: @video.height,
      has_audio: @video.has_audio,
      created_at: @video.created_at.iso8601,
      playable_at: @video.playable_at&.iso8601,
      ready_at: @video.ready_at&.iso8601,
      error: @video.error_code ? { code: @video.error_code } : nil,
      media: @video.media_info.presence,
      run: run && run_json(run),
      renditions: run ? run.renditions.published.order(:height).map { |r| rendition_json(r) } : []
    }
  end

  private

  def run_json(run)
    {
      id: run.public_id,
      kind: run.kind,
      status: run.status,
      started_at: run.started_at&.iso8601,
      first_playable_at: run.first_playable_at&.iso8601,
      finished_at: run.finished_at&.iso8601,
      features: run.features,
      transcript_status: run.transcript_status,
      stages: run.stage_runs.where.not(stage: "frame").order(:id).map do |stage|
        {
          stage: stage.stage,
          rung: stage.rung.presence,
          status: stage.status,
          progress: stage.progress.to_f,
          attempts: stage.attempts,
          started_at: stage.started_at&.iso8601,
          finished_at: stage.finished_at&.iso8601,
          duration_seconds: stage.started_at && stage.finished_at ? (stage.finished_at - stage.started_at).round(3) : nil,
          error: stage.error,
          metrics: stage.metrics.presence
        }.compact
      end
    }
  end

  def rendition_json(rendition)
    {
      name: rendition.name,
      width: rendition.width,
      height: rendition.height,
      codecs: rendition.codecs,
      frame_rate: rendition.frame_rate&.to_f,
      peak_bandwidth: rendition.peak_bandwidth,
      average_bandwidth: rendition.average_bandwidth,
      bytes: rendition.bytes
    }
  end
end
