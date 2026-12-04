require "rails_helper"

RSpec.describe "Rate limits", type: :request do
  around do |example|
    original = Rack::Attack.cache.store
    Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rack::Attack.cache.store = original
  end

  it "blocks an IP after a burst of failed authentication" do
    Rack::Attack::LIMIT_FAILED_AUTH.times do
      get "/v1/tenant", headers: { "Authorization" => "Bearer mek_bad_bad" }
    end
    expect(response).to have_http_status(:unauthorized)

    get "/v1/tenant", headers: { "Authorization" => bearer(issue_api_key.last) }
    expect(response).to have_http_status(:too_many_requests)
    expect(JSON.parse(response.body).dig("error", "code")).to eq("rate_limited")
  end

  it "never limits health checks" do
    Rack::Attack::LIMIT_FAILED_AUTH.times { get "/v1/tenant" }
    get "/healthz"
    expect(response).to have_http_status(:ok)
  end
end
