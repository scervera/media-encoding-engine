module Internal
  module V1
    # Worker protocol. Reachable only with a worker token.
    class BaseController < ApplicationController
      include WorkerAuthentication

      PROTOCOL_VERSION = 1
      PROTOCOL_HEADER = "Engine-Protocol-Version".freeze

      before_action :check_protocol_version

      private

      # Workers send the protocol version they speak. The server accepts the current
      # version and the one before it, so an older agent keeps working for one release.
      def check_protocol_version
        version = request.headers[PROTOCOL_HEADER].presence&.to_i || PROTOCOL_VERSION
        response.headers[PROTOCOL_HEADER] = PROTOCOL_VERSION.to_s
        return if version.between?(PROTOCOL_VERSION - 1, PROTOCOL_VERSION)

        render_error(:upgrade_required, "unsupported_protocol_version",
          "Protocol version #{version} is not supported; this server speaks #{PROTOCOL_VERSION}")
      end
    end
  end
end
