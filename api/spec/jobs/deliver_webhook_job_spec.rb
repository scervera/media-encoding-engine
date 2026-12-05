require "rails_helper"

RSpec.describe DeliverWebhookJob do
  let(:insecure) { true }
  let(:receiver) { HttpReceiver.new(*answers) }
  let(:answers) { [ "HTTP/1.1 204 No Content\r\n\r\n" ] }
  let(:endpoint) { create(:webhook_endpoint, url: receiver.url, events: %w[video.ready]) }
  let(:video) { start_video(tenant: endpoint.tenant, external_ref: "sermon_1") }
  let(:delivery) do
    Webhooks::Emit.call("video.ready", video.current_run)
    WebhookDelivery.last
  end

  before { allow(MediaEngine::SourceUrl).to receive(:insecure_allowed?) { insecure } }
  after { receiver.close }

  it "sends the event, signed with the old secret too during a rotation" do
    old = endpoint.secret
    endpoint.rotate_secret!
    described_class.perform_now(delivery.id)
    expect(delivery.reload).to have_attributes(status: "delivered", attempts: 1, last_response_code: 204, next_attempt_at: nil)

    request = receiver.requests.sole
    event = JSON.parse(request[:body])
    expect(event).to include("id" => /\Aevt_/, "type" => "video.ready", "tenant_id" => endpoint.tenant.public_id)
    expect(event["data"]).to include("video_id" => video.public_id, "external_ref" => "sermon_1", "run_id" => video.current_run.public_id)
    time, *signatures = request[:head][/engine-signature: (.*)\r/i, 1].split(",")
    expect(time.delete_prefix("t=").to_i).to be_within(5).of(Time.current.to_i)
    expected = [ endpoint.secret, old ].map { |secret| "v1=#{OpenSSL::HMAC.hexdigest("SHA256", secret, "#{time.delete_prefix("t=")}.#{request[:body]}")}" }
    expect(signatures).to eq(expected)
  end

  it "does not deliver the same event twice" do
    2.times { described_class.perform_now(delivery.id) }
    expect(receiver.requests.size).to eq(1)
  end

  context "when the receiver fails, or redirects" do
    let(:answers) { [ "HTTP/1.1 302 Found\r\nLocation: http://169.254.169.254/\r\n\r\n", "HTTP/1.1 500 Oops\r\n\r\n#{"x" * 5000}" ] }

    it "retries on schedule and keeps the start of the answer" do
      described_class.perform_now(delivery.id)
      expect(delivery.reload).to have_attributes(status: "pending", attempts: 1, last_response_code: 302)
      expect(delivery.next_attempt_at).to be_within(5.seconds).of(1.minute.from_now)
      expect { DeliverDueWebhooksJob.perform_now }.not_to have_enqueued_job(described_class)

      travel 61.seconds
      expect { DeliverDueWebhooksJob.perform_now }.to have_enqueued_job(described_class).with(delivery.id)
      described_class.perform_now(delivery.id)
      expect(delivery.reload).to have_attributes(attempts: 2, last_response_code: 500, last_response_body: "x" * 1024)
      expect(delivery.next_attempt_at).to be_within(5.seconds).of(5.minutes.from_now)
    end

    it "gives up after the last retry" do
      delivery.update!(attempts: 6)
      described_class.perform_now(delivery.id)
      expect(delivery.reload).to have_attributes(status: "failed", attempts: 7, next_attempt_at: nil)
    end
  end

  context "when the URL leads to a private address" do
    let(:insecure) { false }
    let(:endpoint) { create(:webhook_endpoint, events: %w[video.ready]) }

    it "does not connect" do
      endpoint.update_columns(url: receiver.url)
      described_class.perform_now(delivery.id)
      expect(receiver.requests).to be_empty
      expect(delivery.reload).to have_attributes(status: "pending", last_response_code: nil, last_response_body: /private/)
    end
  end

  it "stops for an endpoint that was switched off" do
    id = delivery.id
    endpoint.update!(active: false)
    described_class.perform_now(id)
    expect(delivery.reload.status).to eq("failed")
    expect(receiver.requests).to be_empty
  end
end
