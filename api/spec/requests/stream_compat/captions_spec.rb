require "rails_helper"

RSpec.describe "Stream-compatible captions", type: :request do
  let(:tenant) { create(:tenant, compat_account_id: "acc123") }
  let(:token) { ApiKey.issue!(tenant: tenant, label: "app", scopes: %w[compat]).last }
  let(:worker) { Worker.issue!(name: "w-#{SecureRandom.hex(2)}", kind: "mac").first }
  let(:video) { start_video(tenant: tenant) }
  let(:run) { video.current_run }

  before do
    stub_public_dns
    run.update!(first_playable_at: Time.current, source_bytes: 1_000, source_sha256: "a" * 64)
    video.update!(duration_seconds: 600, has_audio: true)
  end

  def call(method, path, status: 200)
    public_send(method, "/compat/accounts/acc123/stream/#{video.compat_uid}/#{path}", headers: { "Authorization" => bearer(token) })
    expect(response.status).to eq(status), response.body
    response.media_type == "application/json" ? JSON.parse(response.body) : response.body
  end

  def complete_transcript(language: "en")
    item = Pipeline::Coordinator.claim(worker, [], stages: [ "transcribe" ])
    Pipeline::Coordinator.complete!(item, item.lease_token, {
      "assets" => [ { "kind" => "transcript_vtt", "path" => "transcript/transcript.vtt", "bytes" => 20 } ],
      "transcript" => { "language" => language, "model" => "large-v3-turbo", "duration_seconds" => 600.0 }
    })
  end

  it "makes captions with the transcribe stage and serves the WebVTT file" do
    expect(call(:get, "captions")["result"]).to eq([])
    expect(call(:get, "captions/en/vtt", status: 404)["errors"].first["code"]).to eq(10_003)

    caption = { "language" => "en", "label" => "English (auto-generated)", "generated" => true, "status" => "inprogress" }
    expect(call(:post, "captions/en/generate")["result"]).to eq(caption)
    expect(call(:post, "captions/en/generate")["result"]).to eq(caption) # asking twice starts nothing more
    items = run.work_items.where(stage: "transcribe")
    expect(items.count).to eq(1)
    expect(items.first.payload).to include("language" => "en", "output_prefix" => run.output_prefix,
                                           "source" => { "bytes" => 1_000, "sha256" => "a" * 64 }, "timeout_seconds" => 1_200)
    expect(call(:get, "captions")["result"]).to eq([ caption ])

    complete_transcript
    storage = instance_double(MediaEngine::Storage)
    allow(MediaEngine::Storage).to receive(:default).and_return(storage)
    allow(storage).to receive(:get).with("#{run.output_prefix}transcript/transcript.vtt").and_return("WEBVTT\n\n")
    expect(call(:get, "captions")["result"]).to eq([ caption.merge("status" => "ready") ])
    expect(call(:get, "captions/en/vtt")).to eq("WEBVTT\n\n")
    expect(response.media_type).to eq("text/vtt")
    expect(run.reload.status).to eq("running") # the run itself is untouched
  end

  it "reports a failure, and starts over when asked again" do
    call(:post, "captions/es/generate")
    item = Pipeline::Coordinator.claim(worker, [], stages: [ "transcribe" ])
    Pipeline::Coordinator.fail!(item, item.lease_token, error_code: "transcribe_failed", retryable: false)
    expect(call(:get, "captions")["result"].first).to include("language" => "es", "status" => "error",
                                                              "errorReasonCode" => "transcribe_failed", "errorReasonText" => "Speech recognition failed on this video.")

    expect(call(:post, "captions/es/generate")["result"]).to include("status" => "inprogress")
    expect(run.work_items.where(stage: "transcribe", status: "available").count).to eq(1)
  end

  it "lists a transcript made at upload under the language it found" do
    run.update!(features: run.features.merge("transcript" => { "language" => "auto" }), transcript_status: "pending")
    expect(call(:get, "captions")["result"]).to eq([]) # the language is not known yet
    Pipeline::Stages.create_transcribe_item(run, { "language" => "auto" }, 600, {})
    complete_transcript(language: "pt")
    expect(call(:get, "captions")["result"]).to eq([ { "language" => "pt", "label" => "Portuguese (auto-generated)",
                                                       "generated" => true, "status" => "ready" } ])
  end

  it "transcribes every copy for a tenant that asks, and waits for that transcript" do
    tenant.update!(config: { "compat_captions" => "auto" })
    post "/compat/accounts/acc123/stream/copy", params: { url: "https://bucket.example/a.mp4" },
                                                headers: { "Authorization" => bearer(token) }, as: :json
    copied = tenant.videos.find_by!(compat_uid: JSON.parse(response.body)["result"]["uid"])
    expect(copied.current_run).to have_attributes(features: include("transcript" => include("language" => "auto")),
                                                  transcript_status: "pending")

    run.update!(features: run.features.merge("transcript" => { "language" => "auto" }), transcript_status: "running")
    Pipeline::Stages.create_transcribe_item(run, { "language" => "auto" }, 600, {})
    expect(call(:post, "captions/en/generate")["result"]).to include("language" => "en", "status" => "inprogress")
    expect(run.work_items.find_by(stage: "transcribe").payload["language"]).to eq("auto") # left alone
  end

  it "does not transcribe copies by default" do
    post "/compat/accounts/acc123/stream/copy", params: { url: "https://bucket.example/a.mp4" },
                                                headers: { "Authorization" => bearer(token) }, as: :json
    expect(tenant.videos.last.current_run.transcript_status).to eq("not_requested")
  end

  it "keeps one language a video" do
    call(:post, "captions/en/generate")
    json = call(:post, "captions/fr/generate", status: 400)
    expect(json["errors"].first["message"]).to start_with("caption_language_taken: This video already has captions in English (en).")
  end

  it "says why captions failed" do
    call(:post, "captions/en/generate")
    item = Pipeline::Coordinator.claim(worker, [], stages: [ "transcribe" ])
    Pipeline::Coordinator.fail!(item, item.lease_token, error_code: "source_expired", retryable: false)
    expect(call(:get, "captions")["result"]).to eq([ {
      "language" => "en", "label" => "English (auto-generated)", "generated" => true, "status" => "error",
      "errorReasonCode" => "source_expired",
      "errorReasonText" => "The original file was no longer available: its link expired before captions were made."
    } ])
    expect(call(:post, "captions/en/generate")["result"].keys).not_to include("errorReasonCode") # started over

    video.update!(has_audio: false)
    run.update!(transcript_status: "failed")
    expect(call(:get, "captions")["result"].first).to include("errorReasonCode" => "no_audio")
  end

  it "says when the language it heard is not the one asked for" do
    run.update!(features: run.features.merge("transcript" => { "language" => "auto" }), transcript_status: "pending")
    Pipeline::Stages.create_transcribe_item(run, { "language" => "auto" }, 600, {})
    complete_transcript(language: "es")
    json = call(:post, "captions/en/generate", status: 400)
    expect(json["errors"].first).to eq(
      "code" => 10_005,
      "message" => "caption_language_mismatch: The speech in this video was detected as Spanish (es), but captions were " \
                   "requested in English (en). Set the video's language to Spanish, or upload a video spoken in English."
    )
    expect(call(:post, "captions/es/generate")["result"]).to include("status" => "ready")
  end

  it "refuses what it can not do" do
    expect(call(:post, "captions/English/generate", status: 400)["errors"].first["code"]).to eq(10_005)
    video.update!(has_audio: false)
    expect(call(:post, "captions/en/generate")["result"]).to include("status" => "error", "errorReasonCode" => "no_audio")
    expect(run.work_items.where(stage: "transcribe")).to be_empty

    run.update!(first_playable_at: nil)
    expect(call(:post, "captions/en/generate", status: 400)["errors"].first["message"]).to include("can not be played yet")
  end
end
