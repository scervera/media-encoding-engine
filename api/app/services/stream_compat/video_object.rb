module StreamCompat
  # A video as Cloudflare Stream describes it, in API answers and in webhooks.
  class VideoObject
    # Stream's code and text for our error codes.
    ERRORS = {
      "invalid_media" => [ "ERR_MALFORMED_VIDEO", "The file is not a video or is damaged." ],
      "source_unreachable" => [ "ERR_FETCH_ORIGIN_ERROR", "The video could not be downloaded from its URL." ],
      "source_expired" => [ "ERR_FETCH_ORIGIN_ERROR", "The video's URL has expired." ],
      "source_too_large" => [ "ERR_DURATION_EXCEED_CONSTRAINT", "The video is too long or too large." ]
    }.freeze
    UNKNOWN = -1 # Stream's value for a length or size it does not know yet

    def initialize(video)
      @video = video
    end

    def as_json(*)
      base = "#{ENV.fetch("PLAYBACK_BASE_URL", "https://media.iglesium.com").chomp("/")}/#{@video.compat_uid}"
      playable = Playback::Index.run_for(@video).present?
      duration = @video.duration_seconds&.to_f
      {
        uid: @video.compat_uid,
        readyToStream: playable,
        readyToStreamAt: (@video.playable_at&.utc&.iso8601 if playable),
        status: status,
        duration: duration || UNKNOWN,
        input: { width: @video.width || UNKNOWN, height: @video.height || UNKNOWN },
        size: @video.current_run&.source_bytes || 0,
        thumbnail: "#{base}/thumbnails/thumbnail.jpg",
        playback: { hls: "#{base}/manifest/video.m3u8" },
        requireSignedURLs: @video.visibility == "signed",
        allowedOrigins: [],
        # IGLESIUM falls back to meta.duration.
        meta: @video.metadata.merge({ "duration" => duration }.compact),
        created: @video.created_at.utc.iso8601,
        modified: @video.updated_at.utc.iso8601,
        uploaded: @video.created_at.utc.iso8601
      }.compact
    end

    private

    def status
      state = { "created" => "queued", "ready" => "ready", "failed" => "error" }.fetch(@video.status, "inprogress")
      code, text = ERRORS.fetch(@video.error_code, [ "ERR_UNKNOWN", "Processing failed." ]) if state == "error"
      { state: state, pctComplete: format("%.6f", progress(state)), errorReasonCode: code.to_s, errorReasonText: text.to_s }
    end

    # How much of the encoding is done.
    def progress(state)
      return 100 if state == "ready"

      encodes = @video.current_run&.stage_runs&.where(stage: "encode")&.pluck(:progress) || []
      encodes.empty? ? 0 : encodes.sum(&:to_f) / encodes.size
    end
  end
end
