module AuthHelpers
  def issue_api_key(tenant: create(:tenant), scopes: %w[native], label: "test")
    ApiKey.issue!(tenant: tenant, label: label, scopes: scopes)
  end

  def issue_worker_token(name: "worker-#{SecureRandom.hex(3)}", kind: "linux")
    Worker.issue!(name: name, kind: kind)
  end

  def bearer(token)
    "Bearer #{token}"
  end
end
