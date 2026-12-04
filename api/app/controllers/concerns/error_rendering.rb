# One error shape for the whole API: {"error": {"code", "message", "details"}}.
module ErrorRendering
  extend ActiveSupport::Concern

  class ApiError < StandardError
    attr_reader :status, :code, :details

    def initialize(status:, code:, message:, details: nil)
      super(message)
      @status = status
      @code = code
      @details = details
    end
  end

  included do
    rescue_from ApiError do |error|
      render_error(error.status, error.code, error.message, error.details)
    end
    rescue_from ActiveRecord::RecordNotFound do
      render_error(:not_found, "not_found", "Resource not found")
    end
    rescue_from ActionController::ParameterMissing do |error|
      render_error(:unprocessable_content, "invalid_request", error.message)
    end
    rescue_from ActiveRecord::RecordInvalid do |error|
      render_error(:unprocessable_content, "invalid_request", "Validation failed", error.record.errors.to_hash)
    end
  end

  private

  def render_error(status, code, message, details = nil)
    render json: { error: { code: code, message: message, details: details } }, status: status
  end

  def api_error!(status, code, message, details = nil)
    raise ApiError.new(status: status, code: code, message: message, details: details)
  end
end
