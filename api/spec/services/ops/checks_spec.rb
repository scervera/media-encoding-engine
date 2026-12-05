require "rails_helper"

RSpec.describe Ops::Checks do
  let(:keys) { -> { described_class.new.failures.map(&:key) } }

  it "is quiet when nothing is wrong" do
    Worker.issue!(name: "mac", kind: "mac").first.update!(last_seen_at: 1.minute.ago)
    expect(keys.call).to eq([])
  end

  it "reports a worker that stopped checking in, but not one that never started" do
    Worker.issue!(name: "mac", kind: "mac").first.update!(last_seen_at: 6.minutes.ago)
    Worker.issue!(name: "new", kind: "linux")
    expect(keys.call).to eq([ "worker_silent:mac" ])
  end

  it "reports a queue that has waited too long" do
    start_video
    travel 31.minutes
    failure = described_class.new.failures.find { |f| f.key == "queue_age" }
    expect(failure.summary).to include("31 minutes ago", "1 fetch")
  end

  it "reports low scratch disk on a worker seen recently" do
    Worker.issue!(name: "mac", kind: "mac").first.update!(
      last_seen_at: Time.current, capabilities: { "free_disk_bytes" => 15, "total_disk_bytes" => 100 }
    )
    expect(keys.call).to eq([ "disk:mac" ])
  end

  it "reports repeated lease expiries and upload errors" do
    run = start_video.current_run
    item = run.work_items.first
    item.update!(last_error_code: "lease_expired")
    expect(keys.call).to eq([])
    %w[assets encode].each_with_index do |stage, n|
      run.work_items.create!(tenant: run.tenant, stage: stage, rung: n.to_s, last_error_code: "lease_expired")
    end
    expect(keys.call).to include("lease_expiries")
  end

  context "with backups on" do
    around { |example| with_env("BACKUP_ENABLED" => "true") { example.run } }

    it "wants a recent successful backup" do
      expect(keys.call).to eq([ "backup" ])
      DatabaseBackup.create!(status: "succeeded", started_at: 1.hour.ago, finished_at: 1.hour.ago)
      expect(keys.call).to eq([])
      travel 27.hours
      expect(keys.call).to eq([ "backup" ])
    end

    it "includes the last failure's reason" do
      DatabaseBackup.create!(status: "failed", started_at: 1.hour.ago, finished_at: 1.hour.ago, error: "pg_dump: no route")
      expect(described_class.new.failures.first.summary).to include("pg_dump: no route")
    end

    it "wants a passing restore test each week once backups are older than that" do
      backup = DatabaseBackup.create!(status: "succeeded", started_at: 9.days.ago, finished_at: 9.days.ago)
      DatabaseBackup.create!(status: "succeeded", started_at: 1.hour.ago, finished_at: 1.hour.ago)
      expect(keys.call).to eq([ "backup_restore" ])
      backup.update!(verified_at: 2.days.ago)
      expect(keys.call).to eq([])
      backup.update!(verify_error: "relation missing")
      expect(described_class.new.failures.first.summary).to include("relation missing")
    end
  end

  it "summarizes metrics" do
    start_video
    Worker.issue!(name: "mac", kind: "mac").first.update!(last_seen_at: 30.seconds.ago)
    metrics = described_class.new.metrics
    expect(metrics[:queue_depth]).to eq("fetch" => 1)
    expect(metrics[:workers]).to contain_exactly(include(name: "mac", seen_seconds_ago: 30))
  end
end
