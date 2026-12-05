require "rails_helper"

# Answers are checked against Cloudflare's published schema (spec/fixtures/stream).
RSpec.describe "Stream-compatible API", type: :request do
  let(:tenant) { create(:tenant, compat_account_id: "acc123") }
  let(:token) { ApiKey.issue!(tenant: tenant, label: "app", scopes: %w[compat]).last }
  let(:video) { start_video(tenant: tenant, metadata: { "name" => "Sermon" }) }
  let(:schemas) { JSON.parse(Rails.root.join("spec/fixtures/stream/schema.json").read) }

  before { stub_public_dns }

  def call(method, path, schema, status: 200, account: "acc123", **body)
    public_send(method, "/compat/accounts/#{account}/stream/#{path}", params: body.presence, headers: { "Authorization" => bearer(token) }, as: (:json if body.any?))
    expect(response.status).to eq(status), response.body
    json = JSON.parse(response.body)
    expect(JSON::Validator.fully_validate(schemas.fetch(schema), json)).to eq([]) if schema
    json
  end

  it "copies a video from a URL" do
    json = call(:post, "copy", "video", url: "https://bucket.example/a.mp4?sig=x", requireSignedURLs: true, meta: { name: "Sunday" })
    created = tenant.videos.find_by!(compat_uid: json["result"]["uid"])
    expect(created).to have_attributes(visibility: "signed", metadata: { "name" => "Sunday" }, source_url: "https://bucket.example/a.mp4?sig=x")
    expect(json["result"]).to include(
      "readyToStream" => false, "requireSignedURLs" => true, "duration" => -1, "meta" => { "name" => "Sunday" },
      "thumbnail" => "https://media.test/#{created.compat_uid}/thumbnails/thumbnail.jpg",
      "playback" => { "hls" => "https://media.test/#{created.compat_uid}/manifest/video.m3u8" }
    )
    expect(json["result"]["status"]).to include("state" => "inprogress", "pctComplete" => "0.000000")
    expect(response.body).not_to include("sig=x")
  end

  it "reports progress, readiness and errors as Stream does" do
    show = -> { call(:get, video.compat_uid, "video")["result"] }
    run = video.current_run
    create(:work_item, run: run, rung: "360p")
    run.stage_runs.create!(tenant: tenant, stage: "encode", rung: "360p", status: "succeeded", progress: 100)
    run.stage_runs.create!(tenant: tenant, stage: "encode", rung: "720p", status: "running", progress: 50)
    run.update!(first_playable_at: Time.current)
    video.transition_to!(:playable, duration_seconds: 60, width: 1280, height: 720)
    expect(show.call).to include("readyToStream" => true, "duration" => 60.0, "input" => { "width" => 1280, "height" => 720 },
                                 "meta" => { "name" => "Sermon", "duration" => 60.0 })
    expect(show.call["status"]).to include("state" => "inprogress", "pctComplete" => "75.000000")

    video.transition_to!(:ready)
    expect(show.call["status"]).to include("state" => "ready", "pctComplete" => "100.000000", "errorReasonCode" => "")
    video.update!(status: "failed", error_code: "source_expired")
    expect(show.call["status"]).to include("state" => "error", "errorReasonCode" => "ERR_FETCH_ORIGIN_ERROR")
  end

  it "deletes a video" do
    expect(call(:delete, video.compat_uid, nil)).to eq("result" => nil, "success" => true, "errors" => [], "messages" => [])
    expect(video.reload.status).to eq("deleting")
    expect(call(:get, video.compat_uid, "error", status: 404)["errors"].first["code"]).to eq(10_003)
  end

  describe "tokens" do
    it "mints one the edge Worker accepts (the same example is in its tests)" do
      allow(Playback::Token).to receive(:secret).and_return("vector-secret")
      example = instance_double(Video, compat_uid: "c" * 32)
      expect(Playback::Token.mint_jwt(example, Time.at(4_102_444_800))).to eq("eyJhbGciOiJIUzI1NiIsImtpZCI6ImVuZ2luZSJ9.eyJzdWIiOiJjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjYyIsImtpZCI6ImVuZ2luZSIsImV4cCI6NDEwMjQ0NDgwMH0.hXIoCOmV0INQ-X4d6NZafVOEnki0QvMKi8efmTTOlGY")
    end

    it "lasts an hour, or until exp" do
      claims = ->(json) { JSON.parse(Base64.urlsafe_decode64(json["result"]["token"].split(".")[1])) }
      expect(claims.(call(:post, "#{video.compat_uid}/token", "token"))).to include("sub" => video.compat_uid, "exp" => be_within(5).of(1.hour.from_now.to_i))
      expires = 24.hours.from_now.to_i
      expect(claims.(call(:post, "#{video.compat_uid}/token", "token", exp: expires))["exp"]).to eq(expires)
      call(:post, "#{video.compat_uid}/token", "error", status: 400, exp: 2.days.from_now.to_i)
      call(:post, "#{video.compat_uid}/token", "error", status: 400, accessRules: [ { type: "any", action: "block" } ])
    end
  end

  it "answers errors in Cloudflare's envelope, and never with the quota code" do
    other = start_video
    errors = [
      call(:post, "copy", "error", status: 422, url: "http://169.254.169.254/"),
      call(:get, other.compat_uid, "error", status: 404),
      call(:get, video.compat_uid, "error", status: 403, account: "acc999")
    ]
    allow_any_instance_of(ActionDispatch::Request).to receive(:authorization).and_return("Bearer wrong") # rubocop:disable RSpec/AnyInstance
    errors << call(:get, video.compat_uid, "error", status: 401)
    expect(errors.map { |json| json["errors"].first["code"] }).to eq([ 10_005, 10_003, 10_000, 10_000 ])
  end

  it "needs the compat scope" do
    native = ApiKey.issue!(tenant: tenant, label: "native", scopes: %w[native]).last
    get "/compat/accounts/acc123/stream/#{video.compat_uid}", headers: { "Authorization" => bearer(native) }
    expect(response).to have_http_status(:forbidden)
  end

  it "sends Stream's webhook, signed as Cloudflare documents it" do
    receiver = HttpReceiver.new("HTTP/1.1 200 OK\r\n\r\n")
    allow(MediaEngine::SourceUrl).to receive(:insecure_allowed?).and_return(true)
    endpoint = create(:webhook_endpoint, tenant: tenant, kind: "stream_compat", url: receiver.url, events: %w[video.ready video.failed])
    Webhooks::Emit.call("video.playable", video.current_run)
    expect(WebhookDelivery.count).to eq(0)
    video.update!(status: "ready", duration_seconds: 60)
    Webhooks::Emit.call("video.ready", video.reload.current_run)
    DeliverWebhookJob.perform_now(WebhookDelivery.sole.id)

    request = receiver.requests.sole
    expect(JSON.parse(request[:body])).to include("uid" => video.compat_uid, "duration" => 60.0, "status" => include("state" => "ready"))
    time, digest = request[:head].match(/webhook-signature: time=(\d+),sig1=(\h+)\r/i).captures
    expect(digest).to eq(OpenSSL::HMAC.hexdigest("SHA256", endpoint.secret, "#{time}.#{request[:body]}"))
  ensure
    receiver&.close
  end
end
