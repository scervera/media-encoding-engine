require "rails_helper"

RSpec.describe WebhookEndpoint do
  it "requires https and known events" do
    expect(build(:webhook_endpoint, url: "http://app.example/hook")).not_to be_valid
    expect(build(:webhook_endpoint, events: %w[video.exploded])).not_to be_valid
  end

  it "signs with both secrets during rotation" do
    endpoint = create(:webhook_endpoint)
    old_secret = endpoint.secret
    endpoint.rotate_secret!
    expect(endpoint.signing_secrets).to eq([ endpoint.secret, old_secret ])
    travel 25.hours do
      expect(endpoint.signing_secrets).to eq([ endpoint.secret ])
    end
  end
end

RSpec.describe WebhookEndpoint, "url" do
  it "rejects lookalike and credentialed URLs" do
    expect(build(:webhook_endpoint, url: "https://")).not_to be_valid
    expect(build(:webhook_endpoint, url: "https://user:pass@app.example/hook")).not_to be_valid
    expect(build(:webhook_endpoint, url: "https://app.example/hook\njavascript:x")).not_to be_valid
    expect(build(:webhook_endpoint, url: "https://app.example/hook")).to be_valid
  end
end
