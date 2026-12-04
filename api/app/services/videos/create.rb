module Videos
  # POST /v1/videos: validates the request, merges tenant defaults into the
  # features, creates the video and starts its first run. A repeated
  # external_ref returns the existing video instead.
  class Create
    Result = Struct.new(:video, :created, keyword_init: true)

    LADDER_HEIGHTS = Pipeline::PlanBuilder::RUNGS.map { |rung| rung["height"] }.freeze

    def self.call(tenant:, params:)
      new(tenant, params).call
    end

    def initialize(tenant, params)
      @tenant = tenant
      @params = params
    end

    def call
      if (existing = existing_video)
        return Result.new(video: existing, created: false)
      end

      validate_source_url!
      features = Features.resolve(@tenant, @params[:features])
      video = Video.transaction do
        video = @tenant.videos.create!(
          external_ref: @params[:external_ref].presence,
          source_url: @params[:source_url],
          visibility: @params[:visibility].presence || "public",
          metadata: metadata,
          status: "processing"
        )
        Pipeline::Coordinator.start_run!(video, features: features)
        video
      end
      Result.new(video: video, created: true)
    rescue ActiveRecord::RecordNotUnique
      Result.new(video: existing_video || raise, created: false)
    end

    private

    def existing_video
      ref = @params[:external_ref].presence
      ref && @tenant.videos.not_deleted.find_by(external_ref: ref)
    end

    def validate_source_url!
      MediaEngine::SourceUrl.validate!(@params[:source_url].to_s)
    rescue MediaEngine::SourceUrl::Rejected => error
      Rails.logger.warn({ event: "source_url.rejected", tenant: @tenant.public_id, reason: error.message }.to_json)
      raise ErrorRendering::ApiError.new(status: :unprocessable_content, code: "invalid_source_url", message: error.message)
    end

    def metadata
      value = @params[:metadata]
      value = value.to_unsafe_h if value.respond_to?(:to_unsafe_h)
      raise ErrorRendering::ApiError.new(status: :unprocessable_content, code: "invalid_request", message: "metadata must be an object") unless value.nil? || value.is_a?(Hash)
      raise ErrorRendering::ApiError.new(status: :unprocessable_content, code: "invalid_request", message: "metadata is too large") if value.to_json.bytesize > 16.kilobytes

      value || {}
    end
  end
end
