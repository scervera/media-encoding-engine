require "rails_helper"

RSpec.describe "Audio and transcription" do
  let(:worker) { Worker.issue!(name: "w-#{SecureRandom.hex(2)}", kind: "mac").first }
  let(:tenant) { create(:tenant) }
  let(:video) { create(:video, tenant: tenant, status: "processing") }
  let(:run) { video.reload.current_run }
  let(:coordinator) { Pipeline::Coordinator }
  let(:deliveries) { WebhookDelivery.order(:id) }

  before do
    create(:webhook_endpoint, tenant: tenant, events: %w[video.transcript.ready video.transcript.failed])
    create(:webhook_endpoint, tenant: tenant, events: %w[video.ready])
    features = default_features.merge("audio_artifact" => true, "transcript" => { "language" => "auto", "prompt" => "Ruth" })
    coordinator.start_run!(video, features: features)
  end

  def fetch!(fixture = "h264_1080p")
    item = claim!(worker)
    coordinator.complete!(item, item.lease_token, fetch_result(fixture))
  end

  def claim_transcript
    coordinator.claim(worker, [], stages: [ "transcribe" ])
  end

  it "transcribes beside the encodes and announces the result" do
    expect(run.transcript_status).to eq("pending")
    fetch!
    expect(run.work_items.pluck(:stage)).to include("audio", "transcribe")
    expect(coordinator.claim(worker, [], stages: %w[fetch encode]).stage).to eq("encode")

    item = claim_transcript
    expect(item.payload).to include("language" => "auto", "prompt" => "Ruth", "timeout_seconds" => 900, "output_prefix" => run.output_prefix)
    expect(run.reload.transcript_status).to eq("running")
    coordinator.complete!(item, item.lease_token, {
      "assets" => [ { "kind" => "transcript_json", "path" => "transcript/transcript.json", "bytes" => 10 } ],
      "transcript" => { "language" => "en", "model" => "large-v3-turbo", "duration_seconds" => 8.0 }
    })
    expect(run.reload.transcript_status).to eq("succeeded")
    expect(run.artifacts.pluck(:kind, :content_type)).to eq([ %w[transcript_json application/json] ])
    expect(deliveries.pluck(:event)).to eq(%w[video.transcript.ready])
    expect(deliveries.last.payload).to include("type" => "video.transcript.ready", "tenant_id" => tenant.public_id)
    expect(deliveries.last.payload["data"]).to include("run_id" => run.public_id, "video_id" => video.public_id,
                                                       "language" => "en", "model" => "large-v3-turbo", "duration_seconds" => 8.0)
  end

  it "leaves the video alone when transcription fails" do
    fetch!
    item = claim_transcript
    coordinator.fail!(item, item.lease_token, error_code: "transcribe_failed", retryable: false)
    expect(run.reload).to have_attributes(status: "running", transcript_status: "failed")
    expect(video.reload.status).to eq("processing")
    expect(deliveries.last.payload["data"]).to include("error_code" => "transcribe_failed")
  end

  it "has nothing to transcribe without sound" do
    fetch!("no_audio_720p")
    expect(run.work_items.pluck(:stage)).not_to include("audio", "transcribe")
    expect(run.reload).to have_attributes(status: "running", transcript_status: "failed")
    expect(deliveries.last.payload["data"]).to include("error_code" => "no_audio")
  end

  it "waits again when a failed run resumes" do
    item = claim!(worker)
    coordinator.fail!(item, item.lease_token, error_code: "source_expired", retryable: false)
    expect(run.reload.transcript_status).to eq("failed")
    coordinator.resume!(video.reload)
    expect(run.reload.transcript_status).to eq("pending")
  end
end
