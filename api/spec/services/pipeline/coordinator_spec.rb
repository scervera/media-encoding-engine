require "rails_helper"

RSpec.describe Pipeline::Coordinator do
  let(:worker) { Worker.issue!(name: "w-#{SecureRandom.hex(2)}", kind: "linux").first }
  let!(:video) { start_video }
  let(:run) { video.current_run }

  it "starts a run with an available fetch item" do
    expect(run.status).to eq("running")
    expect(run.work_items.pluck(:stage, :status)).to eq([ %w[fetch available] ])
  end

  describe ".claim" do
    it "leases the item to one worker only" do
      run
      item = claim!(worker)
      expect(item).to have_attributes(status: "leased", lease_owner: worker, attempts: 1, acknowledged_at: nil)
      # Short until the worker acknowledges with its first heartbeat.
      expect(item.lease_expires_at).to be_within(2.seconds).of(20.seconds.from_now)
      expect(claim!(Worker.issue!(name: "other", kind: "linux").first)).to be_nil
    end

    it "routes on requirements and picks by priority" do
      run.work_items.first.update!(requires: [ "videotoolbox" ])
      expect(claim!(worker, [ "cores" ])).to be_nil
      expect(claim!(worker, %w[cores videotoolbox])).to be_present
    end

    it "does not hand out items that are waiting for a retry" do
      run.work_items.first.update!(available_at: 1.minute.from_now)
      expect(claim!(worker)).to be_nil
    end
  end

  describe "completing fetch" do
    it "records media info, builds the plan, and creates the encode and assets items" do
      item = claim!(worker)
      described_class.complete!(item, item.lease_token, fetch_result)

      video.reload
      expect(video).to have_attributes(width: 1920, height: 1080, has_audio: true, kind: "video")
      expect(run.reload.plan["rungs"].map { |r| r["name"] }).to eq(%w[360p 720p 480p])
      expect(run.work_items.order(:priority, :id).pluck(:stage, :rung))
        .to eq([ [ "fetch", "" ], %w[encode 360p], %w[encode 720p], %w[encode 480p], [ "assets", "" ] ])
      encode = run.work_items.find_by(stage: "encode", rung: "360p")
      expect(encode).to have_attributes(rung: "360p", status: "available", priority: described_class::FIRST_RUNG_PRIORITY)
      expect(encode.payload).to include("output_prefix" => "#{run.output_prefix}hls/360p/", "segment_seconds" => 6, "frame_rate" => 30)
      expect(encode.payload["source"]).to eq("bytes" => 1_660_022, "sha256" => "a" * 64)
      expect(run.stage_runs.pluck(:stage, :status)).to include(%w[fetch succeeded], %w[probe succeeded])
    end

    it "puts a rung that can be copied first" do
      expect(run.work_items.first.payload["find_segment_cuts"]).to be(false) # off unless the tenant opts in
      item = claim!(worker)
      described_class.complete!(item, item.lease_token, fetch_result("h264_720p_2997").merge("segment_cuts" => [ 6.0 ]))
      expect(run.work_items.where(stage: "encode").order(:priority, :id).pluck(:rung)).to eq(%w[720p 360p 480p])
      expect(run.work_items.where(stage: "encode").map { |i| i.payload["segment_cuts"] }.uniq).to eq([ [ 6.0 ] ])
    end

    it "gives an audio-only source one audio rung and no thumbnails" do
      item = claim!(worker)
      described_class.complete!(item, item.lease_token, fetch_result("audio_only"))
      expect(run.work_items.where.not(stage: "fetch").pluck(:stage, :rung)).to eq([ %w[encode audio] ])
      expect(video.reload).to have_attributes(kind: "audio", status: "processing")
    end

    it "fails the run with invalid_media for an unplayable probe" do
      item = claim!(worker)
      described_class.complete!(item, item.lease_token, fetch_result.merge("probe" => { "streams" => [], "format" => {} }))
      expect(video.reload).to have_attributes(status: "failed", error_code: "invalid_media")
    end

    it "fails the run with source_too_large past the tenant's limits" do
      video.tenant.update!(config: { "max_source_bytes" => 1000 })
      item = claim!(worker)
      described_class.complete!(item, item.lease_token, fetch_result)
      expect(video.reload.error_code).to eq("source_too_large")
    end

    it "treats a duplicate complete from the same lease as done, and rejects other leases" do
      item = claim!(worker)
      described_class.complete!(item, item.lease_token, fetch_result)
      expect(described_class.complete!(item.reload, item.lease_token, fetch_result)).to eq(:already_completed)
      expect(run.work_items.where(stage: "encode").count).to eq(3)
      expect { described_class.complete!(item, "someone-else", fetch_result) }.to raise_error(described_class::LeaseLost)
    end
  end

  describe "leases" do
    it "rejects heartbeats and completes after the lease expires" do
      item = claim!(worker)
      travel 121.seconds do
        expect { described_class.heartbeat!(item, item.lease_token) }.to raise_error(described_class::LeaseLost)
        expect { described_class.complete!(item, item.lease_token, fetch_result) }.to raise_error(described_class::LeaseLost)
      end
    end

    it "acknowledges, extends the lease and records progress on heartbeat" do
      item = claim!(worker)
      travel 5.seconds
      described_class.heartbeat!(item, item.lease_token)
      expect(item.reload.acknowledged_at).to be_present
      travel 100.seconds do
        described_class.heartbeat!(item, item.lease_token, progress: 42.5)
        expect(item.reload.lease_expires_at).to be_within(5.seconds).of(120.seconds.from_now)
        expect(described_class.stage_run_for(item).progress).to eq(42.5)
      end
    end

    it "requeues an unacknowledged claim at once, without using an attempt (lost claim response)" do
      item = claim!(worker)
      travel 21.seconds
      replacement = Worker.issue!(name: "replacement", kind: "linux").first
      reclaimed = claim!(replacement)
      expect(reclaimed.id).to eq(item.id)
      expect(reclaimed).to have_attributes(lease_owner: replacement, attempts: 1, last_error_code: nil)
      expect(described_class.stage_run_for(reclaimed)).to have_attributes(status: "running", attempts: 1)
      expect { described_class.heartbeat!(item, item.lease_token) }.to raise_error(described_class::LeaseLost)
    end

    it "lets the sweeper requeue unacknowledged claims too" do
      item = claim!(worker)
      travel 21.seconds
      described_class.expire_leases!
      expect(item.reload).to have_attributes(status: "available", attempts: 0, available_at: nil, last_error_code: nil)
      expect(described_class.stage_run_for(item)).to have_attributes(status: "pending", attempts: 0)
    end

    it "makes an item available again when its worker stops heartbeating (crashed worker)" do
      item = claim!(worker)
      described_class.heartbeat!(item, item.lease_token)
      travel 121.seconds
      described_class.expire_leases!
      expect(item.reload).to have_attributes(status: "available", last_error_code: "lease_expired", lease_owner_id: nil)

      travel 31.seconds
      reclaimed = claim!(Worker.issue!(name: "replacement", kind: "linux").first)
      expect(reclaimed.id).to eq(item.id)
      expect(reclaimed.attempts).to eq(2)
      stale_token = "stale"
      expect { described_class.complete!(item, stale_token, fetch_result) }.to raise_error(described_class::LeaseLost)
    end
  end

  describe "scratch disk" do
    it "asks for three times the source on disk for the stages that read the source" do
      item = claim!(worker)
      described_class.complete!(item, item.lease_token, fetch_result(bytes: 1_000_000))
      needs = run.work_items.where.not(stage: "fetch").pluck(:stage, :min_scratch_bytes).uniq
      expect(needs).to all(satisfy { |_stage, bytes| bytes == 3_000_000 })

      expect(described_class.claim(worker, [], free_disk_bytes: 2_000_000)).to be_nil
      expect(described_class.claim(worker, [], free_disk_bytes: 3_000_000)).to be_present
      expect(described_class.claim(worker, [])).to be_present # a worker that does not say is not limited
    end
  end

  describe ".fail!" do
    it "retries transient errors with backoff, then fails the run" do
      item = claim!(worker)
      described_class.fail!(item, item.lease_token, error_code: "source_unreachable", message: "timeout", retryable: true)
      expect(item.reload).to have_attributes(status: "available", attempts: 1)
      expect(item.available_at).to be_within(5.seconds).of(30.seconds.from_now)

      3.times do |n|
        travel_to(item.reload.available_at + 1.second)
        leased = claim!(worker)
        described_class.fail!(leased, leased.lease_token, error_code: "source_unreachable", retryable: true)
        expect(leased.reload.attempts).to eq(n + 2)
      end
      expect(item.reload.status).to eq("failed")
      expect(video.reload).to have_attributes(status: "failed", error_code: "source_unreachable")
      expect(run.reload.status).to eq("failed")
    end

    it "takes an item back from a stopping worker at once, without using an attempt" do
      item = claim!(worker)
      described_class.heartbeat!(item, item.lease_token, progress: 40)
      described_class.fail!(item, item.lease_token, error_code: "worker_shutdown", retryable: true)
      expect(item.reload).to have_attributes(status: "available", attempts: 0, available_at: nil,
                                             lease_owner_id: nil, acknowledged_at: nil)
      expect(described_class.stage_run_for(item)).to have_attributes(status: "pending", progress: 0)

      reclaimed = claim!(Worker.issue!(name: "replacement", kind: "linux").first)
      expect(reclaimed).to have_attributes(id: item.id, attempts: 1)
      expect(video.reload.status).not_to eq("failed")
    end

    it "leaves an item that did not fit for a worker with a bigger disk, without using an attempt" do
      small = Worker.issue!(name: "burst", kind: "linux").first
      small.update!(capabilities: { "free_disk_bytes" => 1_000 })
      item = described_class.claim(small, [], free_disk_bytes: 1_000)
      described_class.fail!(item, item.lease_token, error_code: "disk_pressure", retryable: true)
      expect(item.reload).to have_attributes(status: "available", attempts: 0, min_scratch_bytes: 1_001)

      expect(described_class.claim(small, [], free_disk_bytes: 1_000)).to be_nil
      expect(described_class.claim(worker, [], free_disk_bytes: 10_000)).to have_attributes(id: item.id)
    end

    it "fails fast on permanent errors" do
      item = claim!(worker)
      described_class.fail!(item, item.lease_token, error_code: "source_expired", message: "403", retryable: false)
      expect(video.reload).to have_attributes(status: "failed", error_code: "source_expired")
    end
  end

  it "does not fail the video when thumbnails fail" do
    item = claim!(worker)
    described_class.complete!(item, item.lease_token, fetch_result)
    assets = run.work_items.find_by!(stage: "assets")
    assets.update!(status: "leased", lease_token: "t", lease_expires_at: 1.minute.from_now, attempts: 1)
    described_class.fail!(assets, "t", error_code: "encode_failed", retryable: false)
    expect(assets.reload.status).to eq("failed")
    expect(video.reload.status).to eq("processing")
    expect(run.reload.status).to eq("running")
  end

  describe ".resume!" do
    it "restarts a run that failed with source_expired" do
      item = claim!(worker)
      described_class.fail!(item, item.lease_token, error_code: "source_expired", retryable: false)
      expect(described_class.resume!(video.reload)).to be(true)
      expect(video.reload).to have_attributes(status: "processing", error_code: nil)
      expect(item.reload).to have_attributes(status: "available", attempts: 0)
      expect(claim!(worker)).to be_present
    end

    it "does not resume runs that failed for other reasons" do
      item = claim!(worker)
      described_class.fail!(item, item.lease_token, error_code: "invalid_media", retryable: false)
      expect(described_class.resume!(video.reload)).to be(false)
    end
  end
end
