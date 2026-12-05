module Internal
  module V1
    class WorkersController < BaseController
      # Capabilities a worker may report. Work items route on these (build spec: "Routing").
      CAPABILITY_KEYS = %i[
        videotoolbox metal_whisper hw_encode cores memory_bytes free_disk_bytes total_disk_bytes
        max_concurrent_encodes os arch agent_version
      ].freeze

      # POST /internal/v1/workers/ping: idle heartbeat with current capabilities.
      def ping
        capabilities = params.fetch(:capabilities, {}).permit(*CAPABILITY_KEYS).to_h
        Current.worker.update!(capabilities: capabilities) if capabilities.any?
        render json: { worker: Current.worker.public_id, server_time: Time.current.iso8601 }
      end
    end
  end
end
