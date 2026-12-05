module Internal
  module V1
    # The pull protocol (build spec: "Worker agents and the work protocol").
    class WorkItemsController < BaseController
      MAX_WAIT_SECONDS = 25
      POLL_INTERVAL = 1.0
      HEARTBEAT_INTERVAL_SECONDS = 30

      before_action :load_item, except: :claim

      # POST /internal/v1/work_items/claim: long-polls up to 25 seconds for an item
      # whose requirements this worker meets. 200 with the item, or 204.
      def claim
        capabilities = params.fetch(:capabilities, {}).permit(*WorkersController::CAPABILITY_KEYS).to_h
        Current.worker.update!(capabilities: capabilities) if capabilities.any?
        names = capabilities.select { |_key, value| value.present? && value != false && value != 0 }.keys

        stages = Array(params[:stages]).map(&:to_s).presence

        deadline = Time.current + params.fetch(:wait_seconds, MAX_WAIT_SECONDS).to_f.clamp(0, MAX_WAIT_SECONDS)
        loop do
          item = Pipeline::Coordinator.claim(Current.worker, names, stages: stages,
                                                                     free_disk_bytes: capabilities["free_disk_bytes"])
          return render(json: { work_item: item_json(item) }) if item
          break if Time.current + POLL_INTERVAL > deadline

          sleep POLL_INTERVAL
        end
        head :no_content
      end

      def heartbeat
        Pipeline::Coordinator.heartbeat!(@item, params[:lease_token], progress: params[:progress])
        render json: { lease_expires_at: @item.reload.lease_expires_at.iso8601 }
      end

      def complete
        result = params.fetch(:result, {}).to_unsafe_h
        outcome = Pipeline::Coordinator.complete!(@item, params[:lease_token], result)
        render json: { status: outcome.to_s }
      end

      def fail
        Pipeline::Coordinator.fail!(
          @item, params[:lease_token],
          error_code: params.require(:error_code).to_s.first(64),
          message: params[:message].to_s,
          retryable: ActiveModel::Type::Boolean.new.cast(params[:retryable]) || false
        )
        render json: { status: @item.reload.status }
      end

      rescue_from Pipeline::Coordinator::LeaseLost do
        render_error(:conflict, "lease_lost", "This worker no longer holds the lease for this work item")
      end

      private

      def load_item
        @item = WorkItem.find(params[:id])
      end

      # The presigned source URL is added here, at claim time, and never stored
      # in the item's payload.
      def item_json(item)
        run = item.run
        video = run.video
        payload = item.payload.merge(
          "run_id" => run.public_id, "video_id" => video.public_id, "tenant_id" => run.tenant.public_id
        )
        payload["source_url"] = video.source_url if item.stage.in?(%w[fetch encode assets audio transcribe])
        {
          id: item.id,
          stage: item.stage,
          rung: item.rung.presence,
          attempt: item.attempts,
          max_attempts: item.max_attempts,
          lease_token: item.lease_token,
          lease_expires_at: item.lease_expires_at.iso8601,
          heartbeat_interval_seconds: HEARTBEAT_INTERVAL_SECONDS,
          payload: payload
        }
      end
    end
  end
end
