require "rails_helper"

RSpec.describe PublishRunJob do
  let(:worker) { Worker.issue!(name: "w1", kind: "linux").first }
  let!(:video) { start_video }
  let(:run) { video.current_run }
  let!(:storage) { stub_storage }

  def complete_fetch_and_encode(max_rungs: "1")
    ENV["PIPELINE_MAX_RUNGS"] = max_rungs
    fetch = claim!(worker)
    Pipeline::Coordinator.complete!(fetch, fetch.lease_token, fetch_result)
  ensure
    ENV.delete("PIPELINE_MAX_RUNGS")
  end

  def complete_encode(rung)
    item = run.work_items.find_by!(stage: "encode", rung: rung)
    item.update!(status: "leased", lease_token: "t-#{rung}", lease_expires_at: 1.minute.from_now, lease_owner: worker)
    Pipeline::Coordinator.complete!(item, "t-#{rung}", encode_result(rung))
  end

  it "publishes the master playlist and marks a single-rung video ready" do
    complete_fetch_and_encode
    expect { complete_encode("360p") }.to have_enqueued_job(described_class).with(run.id)
    perform_enqueued_jobs

    expect(storage).to have_received(:put).with("#{run.output_prefix}hls/master.m3u8", /360p\/index.m3u8/, ready: true)
    expect(video.reload).to have_attributes(status: "ready")
    expect(video.playable_at).to be_present
    expect(run.reload).to have_attributes(status: "succeeded")
    expect(run.first_playable_at).to be_present
    expect(UsageEvent.where(video: video, kind: "encoded_media_seconds").count).to eq(1)
    expect(VideoPresenter.new(video).as_json[:renditions].map { |r| r[:name] }).to eq(%w[360p])
  end

  it "is playable after the first rung and ready after the last (progressive master)" do
    complete_fetch_and_encode(max_rungs: "2")
    complete_encode("360p")
    perform_enqueued_jobs
    expect(storage).to have_received(:put).with(anything, anything, ready: false)
    expect(video.reload.status).to eq("playable")

    complete_encode("720p")
    perform_enqueued_jobs
    expect(storage).to have_received(:put).with(anything, /720p.*360p/m, ready: true)
    expect(video.reload.status).to eq("ready")
  end

  it "is safe to run twice" do
    complete_fetch_and_encode
    complete_encode("360p")
    perform_enqueued_jobs
    described_class.perform_now(run.id)
    expect(video.reload.status).to eq("ready")
    expect(UsageEvent.where(video: video).count).to eq(1)
  end
end
