module V1
  class VideosController < BaseController
    STATUSES = Video::STATUSES

    # POST /v1/videos: create a video and start processing. 202.
    def create
      result = Videos::Create.call(tenant: Current.tenant, params: video_params)
      render json: VideoPresenter.new(result.video), status: result.created ? :accepted : :ok
    end

    def show
      render json: VideoPresenter.new(find_video)
    end

    # GET /v1/videos?external_ref=&status=&cursor=&limit=
    def index
      scope = Current.tenant.videos.includes(current_run: [ :stage_runs, :renditions ])
      scope = scope.where(external_ref: params[:external_ref]) if params[:external_ref].present?
      if params[:status].present?
        api_error!(:unprocessable_content, "invalid_request", "unknown status") unless STATUSES.include?(params[:status])
        scope = scope.where(status: params[:status])
      else
        scope = scope.not_deleted
      end
      records, next_cursor = paginate(scope)
      render json: { data: records.map { |video| VideoPresenter.new(video) }, next_cursor: next_cursor }
    end

    # PATCH /v1/videos/:id: replace an expired source_url (resumes a run that
    # failed with source_expired), or update metadata or visibility.
    def update
      video = find_video
      api_error!(:conflict, "video_deleted", "The video is deleted") if video.status.in?(%w[deleting deleted])

      attributes = {}
      if params.key?(:source_url)
        begin
          MediaEngine::SourceUrl.validate!(params[:source_url].to_s)
        rescue MediaEngine::SourceUrl::Rejected => error
          api_error!(:unprocessable_content, "invalid_source_url", error.message)
        end
        attributes[:source_url] = params[:source_url]
      end
      attributes[:metadata] = metadata_param if params.key?(:metadata)
      if params.key?(:visibility)
        api_error!(:unprocessable_content, "invalid_request", "visibility must be public or signed") unless Video::VISIBILITIES.include?(params[:visibility])
        attributes[:visibility] = params[:visibility]
      end

      # Together, so the edge never keeps serving a video that is now signed.
      Video.transaction do
        video.update!(attributes)
        Playback::Index.write(video) if attributes.key?(:visibility)
      end
      Pipeline::Coordinator.resume!(video) if attributes.key?(:source_url)
      render json: VideoPresenter.new(video.reload)
    end

    # POST /v1/videos/:id/reprocess: 202
    def reprocess
      video = find_video
      Videos::Reprocess.call(video, params.permit(:source_url).to_h.symbolize_keys.merge(params.key?(:features) ? { features: params[:features] } : {}))
      render json: VideoPresenter.new(video.reload), status: :accepted
    end

    # DELETE /v1/videos/:id: 202. video.deleted follows when the files are gone.
    def destroy
      video = find_video
      Videos::Delete.call(video)
      render json: VideoPresenter.new(video.reload), status: :accepted
    end

    private

    def find_video
      Current.tenant.videos.find_by!(public_id: params[:id])
    end

    def video_params
      params.permit(:source_url, :external_ref, :visibility).to_h.symbolize_keys.merge(
        metadata: params[:metadata], features: params[:features]
      )
    end

    def metadata_param
      value = params[:metadata]
      value = value.to_unsafe_h if value.respond_to?(:to_unsafe_h)
      api_error!(:unprocessable_content, "invalid_request", "metadata must be an object") unless value.is_a?(Hash)
      value
    end
  end
end
