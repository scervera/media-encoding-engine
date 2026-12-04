require "swagger_helper"

RSpec.describe "V1 tenant", type: :request do
  let(:tenant) { create(:tenant, name: "iglesium") }
  let(:issued) { issue_api_key(tenant: tenant, scopes: %w[native compat], label: "iglesium-prod") }
  let(:Authorization) { bearer(issued.last) }

  path "/v1/tenant" do
    get "The tenant this API key belongs to" do
      tags "Tenant"
      security [ api_key: [] ]
      produces "application/json"

      response "200", "tenant" do
        schema type: :object, required: %w[id name defaults key], properties: {
          id: { type: :string, example: "ten_0a1b2c3d4e5f6g7h" },
          name: { type: :string },
          defaults: { type: :object, properties: { max_height: { type: :integer }, first_rung: { type: :integer } } },
          key: { type: :object, properties: { label: { type: :string }, scopes: { type: :array, items: { type: :string } } } }
        }
        run_test! do |response|
          body = JSON.parse(response.body)
          expect(body).to include("id" => tenant.public_id, "name" => "iglesium")
          expect(body["defaults"]).to eq("max_height" => 720, "first_rung" => 360)
          expect(issued.first.reload.last_used_at).to be_present
        end
      end

      response "401", "missing or invalid key" do
        let(:Authorization) { "Bearer mek_nope_nope" }
        schema "$ref" => "#/components/schemas/error"
        run_test! { |response| expect(JSON.parse(response.body).dig("error", "code")).to eq("unauthorized") }
      end

      response "403", "key lacks the native scope" do
        let(:issued) { issue_api_key(tenant: tenant, scopes: %w[compat]) }
        schema "$ref" => "#/components/schemas/error"
        run_test!
      end
    end
  end

  it "rejects worker tokens on the native API" do
    _worker, token = issue_worker_token
    get "/v1/tenant", headers: { "Authorization" => bearer(token) }
    expect(response).to have_http_status(:unauthorized)
  end

  it "rejects a revoked key" do
    key, token = issue_api_key
    key.revoke!
    get "/v1/tenant", headers: { "Authorization" => bearer(token) }
    expect(response).to have_http_status(:unauthorized)
  end
end
