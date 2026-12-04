require "swagger_helper"

RSpec.describe "Worker protocol", type: :request do
  let(:issued) { issue_worker_token(name: "mac-studio", kind: "mac") }
  let(:Authorization) { bearer(issued.last) }

  path "/internal/v1/workers/ping" do
    post "Idle heartbeat with current capabilities" do
      tags "Worker protocol"
      security [ worker_token: [] ]
      consumes "application/json"
      produces "application/json"
      parameter name: "Engine-Protocol-Version", in: :header, type: :integer, required: false
      parameter name: :body, in: :body, schema: {
        type: :object,
        properties: { capabilities: { type: :object, example: { videotoolbox: true, metal_whisper: true, cores: 16, free_disk_bytes: 500_000_000_000 } } }
      }
      let(:body) { { capabilities: { videotoolbox: true, cores: 16, injected: "x" } } }

      response "200", "acknowledged" do
        schema type: :object, required: %w[worker server_time], properties: { worker: { type: :string }, server_time: { type: :string } }
        run_test! do
          worker = issued.first.reload
          expect(worker.capabilities).to eq("videotoolbox" => true, "cores" => 16)
          expect(worker.last_seen_at).to be_present
          expect(response.headers["Engine-Protocol-Version"]).to eq("1")
        end
      end

      response "401", "not a worker token" do
        let(:Authorization) { bearer(issue_api_key.last) }
        schema "$ref" => "#/components/schemas/error"
        run_test!
      end

      response "426", "unsupported protocol version" do
        let(:"Engine-Protocol-Version") { 7 }
        schema "$ref" => "#/components/schemas/error"
        run_test!
      end
    end
  end

  it "rejects a disabled worker" do
    issued.first.update!(disabled_at: Time.current)
    post "/internal/v1/workers/ping", headers: { "Authorization" => bearer(issued.last) }, as: :json
    expect(response).to have_http_status(:unauthorized)
  end
end
