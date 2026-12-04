require "rails_helper"

RSpec.describe "OpenAPI document", type: :request do
  it "serves the committed document at /v1/openapi.json" do
    path = Rails.root.join("../docs/openapi.json")
    skip "docs/openapi.json not generated yet" unless File.exist?(path)

    get "/v1/openapi.json"
    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)).to include("openapi" => "3.0.3")
  end
end
