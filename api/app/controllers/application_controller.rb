class ApplicationController < ActionController::API
  include ErrorRendering

  private

  # Extra fields for Lograge's JSON request lines.
  def append_info_to_payload(payload)
    super
    payload[:request_id] = request.request_id
    payload[:tenant_id] = Current.tenant&.public_id
    payload[:worker] = Current.worker&.name
  end
end
