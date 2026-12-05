require "swagger_helper"

RSpec.describe "Worker protocol: work items", type: :request do
  let(:issued) { issue_worker_token(name: "linux-1") }
  let(:worker) { issued.first }
  let(:Authorization) { bearer(issued.last) }
  let!(:video) { start_video(source_url: "https://src.example/sermon.mp4?X-Amz-Signature=secret") }
  let(:run) { video.current_run }

  item_schema = {
    type: :object,
    required: %w[id stage attempt lease_token lease_expires_at heartbeat_interval_seconds payload],
    properties: {
      id: { type: :integer },
      stage: { type: :string, enum: WorkItem::STAGES },
      rung: { type: :string, nullable: true },
      attempt: { type: :integer },
      max_attempts: { type: :integer },
      lease_token: { type: :string },
      lease_expires_at: { type: :string, format: "date-time" },
      heartbeat_interval_seconds: { type: :integer },
      payload: { type: :object, description: "Stage input. Includes the presigned source_url for the stages that read the source." }
    }
  }

  path "/internal/v1/work_items/claim" do
    post "Claim the best eligible work item (long-polls up to 25 seconds)" do
      tags "Worker protocol"
      security [ worker_token: [] ]
      consumes "application/json"
      produces "application/json"
      parameter name: :body, in: :body, schema: {
        type: :object,
        properties: { capabilities: { type: :object }, stages: { type: :array, items: { type: :string, enum: WorkItem::STAGES } }, wait_seconds: { type: :number, maximum: 25 } }
      }
      let(:body) { { capabilities: { cores: 4 }, wait_seconds: 0 } }

      response "200", "a leased work item" do
        schema type: :object, required: %w[work_item], properties: { work_item: item_schema }
        run_test! do |response|
          item = JSON.parse(response.body)["work_item"]
          expect(item).to include("stage" => "fetch", "attempt" => 1)
          expect(item["payload"]).to include("source_url" => video.source_url, "run_id" => run.public_id,
                                             "video_id" => video.public_id, "timeout_seconds" => 1800,
                                             "max_source_bytes" => 20 * 1024**3)
          expect(WorkItem.find(item["id"]).payload).not_to have_key("source_url")
        end
      end

      response "204", "nothing to do" do
        before { run.work_items.update_all(requires: [ "videotoolbox" ]) }
        run_test!
      end
    end
  end

  describe "lease lifecycle" do
    def claim
      post "/internal/v1/work_items/claim", params: { wait_seconds: 0 }, headers: { "Authorization" => bearer(issued.last) }, as: :json
      response.status == 204 ? nil : JSON.parse(response.body)["work_item"]
    end

    def call(action, item, **body)
      post "/internal/v1/work_items/#{item["id"]}/#{action}", params: body, headers: { "Authorization" => bearer(issued.last) }, as: :json
    end

    it "heartbeats, completes, then refuses a stale complete" do
      item = claim
      call(:heartbeat, item, lease_token: item["lease_token"], progress: 50)
      expect(response).to have_http_status(:ok)

      call(:complete, item, lease_token: item["lease_token"], result: fetch_result)
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)["status"]).to eq("completed")
      call(:complete, item, lease_token: item["lease_token"], result: fetch_result)
      expect(JSON.parse(response.body)["status"]).to eq("already_completed")

      call(:heartbeat, item, lease_token: item["lease_token"])
      expect(response).to have_http_status(:conflict)
      expect(JSON.parse(response.body).dig("error", "code")).to eq("lease_lost")

      encode = claim
      expect(encode).to include("stage" => "encode", "rung" => "360p")
      expect(encode["payload"]).to include("source_url" => video.source_url)
    end

    it "records a failure and makes a retryable item available later" do
      item = claim
      call(:fail, item, lease_token: item["lease_token"], error_code: "source_unreachable", message: "timeout", retryable: true)
      expect(response).to have_http_status(:ok)
      expect(JSON.parse(response.body)["status"]).to eq("available")
      expect(claim).to be_nil
    end

    it "rejects a complete with the wrong lease token" do
      item = claim
      call(:complete, item, lease_token: "nope", result: fetch_result)
      expect(response).to have_http_status(:conflict)
    end

    it "is not reachable with an API key" do
      post "/internal/v1/work_items/claim", params: { wait_seconds: 0 }, headers: { "Authorization" => bearer(issue_api_key.last) }, as: :json
      expect(response).to have_http_status(:unauthorized)
    end
  end
end
