module V1
  # How to watch a video and fetch its files.
  class PlaybackController < BaseController
    TTL_RANGE = (60..24.hours.to_i)
    ARTIFACT_KINDS = %w[audio transcript_json transcript_vtt].freeze
    ARTIFACT_TTL = 15.minutes

    before_action :load_video

    # GET /v1/videos/:id/playback
    def show
      render json: links(Playback::Links.new(@video))
    end

    # POST /v1/videos/:id/playback_tokens: one per viewing session.
    def create_token
      ttl = params.fetch(:ttl_seconds, Playback::Token::DEFAULT_TTL.to_i).to_i
      unless TTL_RANGE.cover?(ttl)
        api_error!(:unprocessable_content, "invalid_request", "ttl_seconds must be between #{TTL_RANGE.min} and #{TTL_RANGE.max}")
      end
      result = Playback::Links.new(@video, ttl: ttl.seconds, signed: true)
      render json: links(result).as_json.merge(token: result.token), status: :created
    end

    # GET /v1/videos/:id/artifacts/:kind: a short-lived link straight to storage.
    def artifact
      run = Playback::Index.run_for(@video) || @video.current_run
      artifact = run&.artifacts&.find_by(kind: params[:kind]) if ARTIFACT_KINDS.include?(params[:kind])
      api_error!(:not_found, "not_found", "This video has no such file") unless artifact

      render json: {
        kind: artifact.kind, content_type: artifact.content_type, bytes: artifact.bytes,
        url: MediaEngine::Storage.default.presigned_get("#{run.output_prefix}#{artifact.path}", expires_in: ARTIFACT_TTL.to_i),
        expires_at: ARTIFACT_TTL.from_now.utc.iso8601
      }
    end

    private

    def load_video
      @video = Current.tenant.videos.where.not(status: %w[deleting deleted]).find_by!(public_id: params[:id])
    end

    def links(result)
      api_error!(:conflict, "not_playable", "No part of this video can be played yet") unless result.playable?

      result
    end
  end
end
