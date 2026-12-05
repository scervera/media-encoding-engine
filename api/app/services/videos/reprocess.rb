module Videos
  # POST /v1/videos/:id/reprocess: a new run with its own files. Viewers keep the old run
  # until every rung of the new one is published.
  module Reprocess
    module_function

    def call(video, params)
      features = params.key?(:features) ? Features.resolve(video.tenant, params[:features]) : nil
      if params[:source_url].present?
        begin
          MediaEngine::SourceUrl.validate!(params[:source_url].to_s)
        rescue MediaEngine::SourceUrl::Rejected => error
          raise ErrorRendering::ApiError.new(status: :unprocessable_content, code: "invalid_source_url", message: error.message)
        end
      end

      video.with_lock do
        unless video.can_transition_to?("processing") && video.status != "created"
          raise ErrorRendering::ApiError.new(status: :conflict, code: "not_reprocessable",
                                             message: "Only a ready or failed video can be processed again")
        end
        features ||= video.current_run.features
        video.update!(source_url: params[:source_url]) if params[:source_url].present?
        video.transition_to!(:processing, error_code: nil)
        Pipeline::Coordinator.start_run!(video, features: features, kind: "reprocess")
      end
    end
  end
end
