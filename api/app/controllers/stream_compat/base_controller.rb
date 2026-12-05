module StreamCompat
  # The part of Cloudflare Stream's API that IGLESIUM uses (docs/stream-inventory.md), with
  # Cloudflare's envelope: {"result", "success", "errors", "messages"}.
  class BaseController < ApplicationController
    include ApiKeyAuthentication

    # Cloudflare's numeric codes. IGLESIUM takes 10011 to mean "out of quota": never use it.
    ERROR_CODES = { "unauthorized" => 10_000, "forbidden" => 10_000, "not_found" => 10_003 }.freeze
    BAD_REQUEST = 10_005

    require_api_scope :compat
    before_action :check_account

    private

    def check_account
      return if Current.tenant.compat_account_id.present? && Current.tenant.compat_account_id == params[:account_id]

      render_error(:forbidden, "forbidden", "This key does not belong to the account")
    end

    def render_result(result)
      render json: { result: result, success: true, errors: [], messages: [] }
    end

    def render_error(status, code, message, _details = nil)
      render status: status, json: {
        result: nil, success: false, errors: [ { code: ERROR_CODES.fetch(code, BAD_REQUEST), message: message } ], messages: []
      }
    end
  end
end
