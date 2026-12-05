require "rails_helper"

RSpec.describe PublishRunJob do
  let(:worker) { Worker.issue!(name: "w1", kind: "linux").first }
  let!(:video) { start_video }
  let(:run) { video.current_run }
  let!(:storage) { stub_storage }

  # max_height 360 leaves one rung; 480 leaves two.
  def complete_fetch(max_height: 360)
    run.update!(features: run.features.merge("ladder" => { "max_height" => max_height, "first_rung" => 360 }))
    fetch = claim!(worker)
    Pipeline::Coordinator.complete!(fetch, fetch.lease_token, fetch_result)
  end

  def complete_assets
    item = run.work_items.find_by!(stage: "assets")
    item.update!(status: "leased", lease_token: "t-assets", lease_expires_at: 1.minute.from_now, lease_owner: worker)
    Pipeline::Coordinator.complete!(item, "t-assets", "assets" => [ { "kind" => "poster", "path" => "poster.jpg", "bytes" => 9 } ])
  end

  def complete_encode(rung)
    item = run.work_items.find_by!(stage: "encode", rung: rung)
    item.update!(status: "leased", lease_token: "t-#{rung}", lease_expires_at: 1.minute.from_now, lease_owner: worker)
    Pipeline::Coordinator.complete!(item, "t-#{rung}", encode_result(rung))
  end

  it "publishes the master playlist and marks a single-rung video ready" do
    complete_fetch
    expect { complete_encode("360p") }.to have_enqueued_job(described_class).with(run.id)
    perform_enqueued_jobs

    expect(storage).to have_received(:put).with("#{run.output_prefix}hls/master.m3u8", /360p\/index.m3u8/, ready: true)
    expect(video.reload).to have_attributes(status: "ready")
    expect(video.playable_at).to be_present
    expect(run.reload.first_playable_at).to be_present
    expect(run.status).to eq("running") # thumbnails are still to come; they do not hold up "ready"

    complete_assets
    perform_enqueued_jobs
    expect(run.reload.status).to eq("succeeded")
    expect(run.artifacts.pluck(:kind, :path, :content_type)).to eq([ %w[poster poster.jpg image/jpeg] ])
    expect(UsageEvent.where(video: video, kind: "encoded_media_seconds").count).to eq(1)
    expect(VideoPresenter.new(video).as_json[:renditions].map { |r| r[:name] }).to eq(%w[360p])
  end

  it "is playable after the first rung and ready after the last (progressive master)" do
    complete_fetch(max_height: 480)
    complete_encode("360p")
    perform_enqueued_jobs
    expect(storage).to have_received(:put).with(anything, anything, ready: false)
    expect(video.reload.status).to eq("playable")

    complete_encode("480p")
    perform_enqueued_jobs
    expect(storage).to have_received(:put).with(anything, /480p.*360p/m, ready: true)
    expect(video.reload.status).to eq("ready")
  end

  it "is safe to run twice" do
    complete_fetch
    complete_encode("360p")
    complete_assets
    perform_enqueued_jobs
    2.times { described_class.perform_now(run.id) }
    perform_enqueued_jobs
    expect(video.reload.status).to eq("ready")
    expect(UsageEvent.where(video: video).count).to eq(1)
  end
end
