require "swagger_helper"

RSpec.describe "Webhook endpoints", type: :request do
  let(:key) { issue_api_key }
  let(:tenant) { key.first.tenant }
  let(:Authorization) { bearer(key.last) }
  let(:endpoint) { create(:webhook_endpoint, tenant: tenant) }
  let(:id) { endpoint.public_id }

  fields = {
    id: { type: :string }, url: { type: :string }, events: { type: :array, items: { type: :string, enum: WebhookEndpoint::EVENTS } },
    active: { type: :boolean }, previous_secret_expires_at: { type: :string, nullable: true }, created_at: { type: :string }
  }
  input = { type: :object, properties: fields.slice(:url, :events, :active) }
  with_secret = { type: :object, required: %w[id secret], properties: fields.merge(secret: { type: :string, description: "Shown once" }) }

  path "/v1/webhook_endpoints" do
    get "List webhook endpoints" do
      tags "Webhooks"
      security [ api_key: [] ]
      produces "application/json"
      response "200", "endpoints, without their secrets" do
        before { endpoint && create(:webhook_endpoint) }
        run_test! do |response|
          expect(JSON.parse(response.body)["data"].map { |e| e["id"] }).to eq([ id ])
          expect(response.body).not_to include("whsec_")
        end
      end
    end

    post "Create a webhook endpoint" do
      tags "Webhooks"
      security [ api_key: [] ]
      consumes "application/json"
      produces "application/json"
      parameter name: :body, in: :body, schema: input
      let(:body) { { url: "https://app.example/hooks" } }

      response "201", "created, for every event unless some are named" do
        schema with_secret
        run_test! { |response| expect(JSON.parse(response.body)).to include("events" => WebhookEndpoint::EVENTS, "secret" => /\Awhsec_/) }
      end

      response "422", "not an https URL, or an unknown event" do
        let(:body) { { url: "http://app.example/hooks", events: %w[video.eaten] } }
        schema "$ref" => "#/components/schemas/error"
        run_test! { |response| expect(JSON.parse(response.body).dig("error", "details").keys).to match_array(%w[url events]) }
      end
    end
  end

  path "/v1/webhook_endpoints/{id}" do
    parameter name: :id, in: :path, type: :string
    patch "Change a webhook endpoint" do
      tags "Webhooks"
      security [ api_key: [] ]
      consumes "application/json"
      produces "application/json"
      parameter name: :body, in: :body, schema: input
      let(:body) { { active: false } }
      response "200", "changed" do
        run_test! { expect(endpoint.reload.active).to be(false) }
      end
    end

    delete "Delete a webhook endpoint" do
      tags "Webhooks"
      security [ api_key: [] ]
      response "204", "deleted" do
        run_test! { expect(WebhookEndpoint.exists?(endpoint.id)).to be(false) }
      end
      response "404", "another tenant's" do
        let(:id) { create(:webhook_endpoint).public_id }
        run_test!
      end
    end
  end

  path "/v1/webhook_endpoints/{id}/rotate_secret" do
    parameter name: :id, in: :path, type: :string
    post "Replace the signing secret; the old one also signs for 24 hours" do
      tags "Webhooks"
      security [ api_key: [] ]
      produces "application/json"
      response "200", "the new secret" do
        schema with_secret
        run_test! { |response| expect(JSON.parse(response.body)["secret"]).to eq(endpoint.reload.secret) }
      end
    end
  end

  path "/v1/videos/{id}/reprocess" do
    parameter name: :id, in: :path, type: :string
    post "Process a ready or failed video again; viewers keep the old version until the new one is complete" do
      tags "Videos"
      security [ api_key: [] ]
      consumes "application/json"
      produces "application/json"
      parameter name: :body, in: :body, schema: {
        type: :object,
        properties: { source_url: { type: :string, description: "A fresh presigned URL, if the old one has expired" },
                      features: { type: :object, description: "As for creating a video. Default: the last run's" } }
      }
      let(:id) { start_video(tenant: tenant).public_id }
      let(:body) { {} }

      response "202", "processing" do
        before { Video.find_by!(public_id: id).update!(status: "ready") }
        run_test! { |response| expect(JSON.parse(response.body)).to include("status" => "processing") }
      end
      response "409", "still being processed" do
        schema "$ref" => "#/components/schemas/error"
        run_test!
      end
    end
  end

  path "/v1/videos/{id}" do
    parameter name: :id, in: :path, type: :string
    delete "Delete a video and its files; video.deleted follows when they are gone" do
      tags "Videos"
      security [ api_key: [] ]
      produces "application/json"
      let(:id) { start_video(tenant: tenant).public_id }
      response "202", "deleting" do
        run_test! { |response| expect(JSON.parse(response.body)["status"]).to eq("deleting") }
      end
    end
  end
end
