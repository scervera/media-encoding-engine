module Internal
  module V1
    # Called by the edge Worker, with its own secret, for a frame that does not exist yet.
    class FramesController < ApplicationController
      include BearerToken

      STATUSES = { ready: :ok, limit: :too_many_requests, failed: :unprocessable_content, timeout: :gateway_timeout }.freeze

      before_action :authenticate_edge!

      # POST /internal/v1/frames: waits until the frame is in the bucket.
      def create
        run = ProcessingRun.find_by!(public_id: params.require(:run_id).to_s)
        time, height = params.require(:time).to_i, params.require(:height).to_i
        unless run.renditions.published.any? && Playback::Frames.valid?(run, time, height)
          api_error!(:unprocessable_content, "invalid_request", "There is no such frame")
        end
        outcome = Playback::Frames.call(run, time: time, height: height)
        render json: { status: outcome }, status: STATUSES.fetch(outcome)
      end

      private

      def authenticate_edge!
        secret = ENV["EDGE_SECRET"].presence
        return if secret && ActiveSupport::SecurityUtils.secure_compare(bearer_token.to_s, secret)

        render_unauthorized
      end
    end
  end
end
