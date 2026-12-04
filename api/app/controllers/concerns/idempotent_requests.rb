require "digest"

# Honors an Idempotency-Key header on POST requests for 24 hours. A repeat with the
# same key and body replays the stored response. The same key with a different body
# is rejected. A repeat while the first request is still running gets 409.
module IdempotentRequests
  extend ActiveSupport::Concern

  HEADER = "Idempotency-Key".freeze
  MAX_KEY_LENGTH = 255

  included do
    around_action :with_idempotency, if: -> { request.post? && request.headers[HEADER].present? }
  end

  private

  def with_idempotency
    key = request.headers[HEADER].to_s
    return api_error!(:unprocessable_content, "invalid_request", "#{HEADER} is too long") if key.length > MAX_KEY_LENGTH

    fingerprint = Digest::SHA256.hexdigest([ request.method, request.path, request.raw_post ].join("\n"))
    IdempotencyKey.where(tenant: Current.tenant, key: key).where("created_at <= ?", IdempotencyKey::TTL.ago).delete_all
    existing = IdempotencyKey.find_by(tenant: Current.tenant, key: key)

    if existing
      return api_error!(:conflict, "request_in_progress", "A request with this #{HEADER} is still being processed") if existing.response_status.nil?
      return api_error!(:unprocessable_content, "idempotency_key_reused", "#{HEADER} was used with a different request") if existing.request_fingerprint != fingerprint

      response.headers["Idempotent-Replayed"] = "true"
      return render json: existing.response_body, status: existing.response_status
    end

    begin
      record = IdempotencyKey.create!(tenant: Current.tenant, key: key, request_fingerprint: fingerprint)
    rescue ActiveRecord::RecordNotUnique
      return api_error!(:conflict, "request_in_progress", "A request with this #{HEADER} is still being processed")
    end

    yield

    if response.status >= 500
      record.destroy
    else
      record.update!(response_status: response.status, response_body: JSON.parse(response.body.presence || "null"))
    end
  rescue StandardError
    record&.destroy if record&.response_status.nil? && record&.persisted?
    raise
  end
end
