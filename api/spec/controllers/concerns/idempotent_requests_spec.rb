require "rails_helper"

RSpec.describe IdempotentRequests, type: :controller do
  controller(V1::BaseController) do
    cattr_accessor :calls, default: 0

    def create
      self.class.calls += 1
      api_error!(:service_unavailable, "boom", "boom") if params[:fail]
      render json: { call: self.class.calls, name: params[:name] }, status: :created
    end
  end

  let(:tenant) { create(:tenant) }

  before do
    request.headers["Authorization"] = bearer(issue_api_key(tenant: tenant).last)
    controller.class.calls = 0
  end

  def post_with_key(key, body)
    request.headers["Idempotency-Key"] = key
    post :create, params: body, as: :json
  end

  it "replays the stored response for a repeated key and body" do
    post_with_key("k1", { name: "a" })
    expect(response).to have_http_status(:created)
    post_with_key("k1", { name: "a" })
    expect(response).to have_http_status(:created)
    expect(response.headers["Idempotent-Replayed"]).to eq("true")
    expect(JSON.parse(response.body)).to eq("call" => 1, "name" => "a")
    expect(controller.class.calls).to eq(1)
  end

  it "rejects the same key with a different body" do
    post_with_key("k2", { name: "a" })
    post_with_key("k2", { name: "b" })
    expect(response).to have_http_status(:unprocessable_content)
    expect(JSON.parse(response.body).dig("error", "code")).to eq("idempotency_key_reused")
  end

  it "answers 409 while the first request is still in progress" do
    IdempotencyKey.create!(tenant: tenant, key: "k3", request_fingerprint: "x")
    post_with_key("k3", { name: "a" })
    expect(response).to have_http_status(:conflict)
  end

  it "does not store server errors, so a retry runs again" do
    post_with_key("k4", { fail: true })
    expect(response).to have_http_status(:service_unavailable)
    expect(IdempotencyKey.where(key: "k4")).to be_empty
  end

  it "forgets keys after 24 hours" do
    post_with_key("k5", { name: "a" })
    travel 25.hours do
      post_with_key("k5", { name: "a" })
      expect(response.headers["Idempotent-Replayed"]).to be_nil
      expect(controller.class.calls).to eq(2)
    end
  end

  it "scopes keys to the tenant" do
    post_with_key("k6", { name: "a" })
    request.headers["Authorization"] = bearer(issue_api_key.last)
    post_with_key("k6", { name: "a" })
    expect(response.headers["Idempotent-Replayed"]).to be_nil
  end

  it "ignores requests without the header" do
    post :create, params: { name: "a" }, as: :json
    post :create, params: { name: "a" }, as: :json
    expect(controller.class.calls).to eq(2)
  end
end
