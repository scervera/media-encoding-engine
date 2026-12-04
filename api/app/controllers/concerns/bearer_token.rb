module BearerToken
  private

  def bearer_token
    header = request.authorization.to_s
    header.start_with?("Bearer ") ? header.delete_prefix("Bearer ").strip : nil
  end

  # Failed auth always gets the same generic answer.
  def render_unauthorized
    Rack::Attack.record_failed_auth(request.ip)
    Rails.logger.warn({ event: "auth_failed", ip: request.ip, path: request.path }.to_json)
    render_error(:unauthorized, "unauthorized", "Missing or invalid credentials")
  end
end
