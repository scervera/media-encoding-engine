require "rails_helper"

RSpec.describe Burst::Scaler do
  let(:provisioner) do
    Class.new(Burst::Provisioner) do
      attr_accessor :count, :fail_with

      def initialize = @count = 0
      def name = "fake"
      def running = count

      def scale_to(n)
        raise Burst::Provisioner::Error, fail_with if fail_with

        self.count = n
      end
    end.new
  end

  around { |example| with_env("BURST_MAX" => "3") { example.run } }

  def waiting(count, stage: "encode", **attributes)
    run = start_video.current_run
    count.times do |n|
      run.work_items.create!(tenant: run.tenant, stage: stage, rung: "r#{n}", status: "available", **attributes)
    end
  end

  def scale! = described_class.new(provisioner).run!

  it "leaves a short queue to the Mac, then starts workers once it has waited" do
    waiting(3)
    expect(scale!.to).to eq(0)
    travel 6.minutes
    expect(scale!).to have_attributes(from: 0, to: 2) # 3 encodes and the fetch, 2 per worker
    expect(provisioner.count).to eq(2)
    expect(BurstScaleEvent.last).to have_attributes(from_count: 0, to_count: 2, provisioner: "fake")
  end

  it "never goes past BURST_MAX" do
    waiting(20)
    travel 6.minutes
    expect(scale!.to).to eq(3)
  end

  it "ignores work burst workers cannot take" do
    waiting(4, stage: "transcribe")
    waiting(4, requires: [ "videotoolbox" ])
    waiting(4, min_scratch_bytes: 50_000_000_000)
    WorkItem.where(stage: "fetch").delete_all
    travel 10.minutes
    expect(scale!.to).to eq(0)
  end

  it "waits out the cooldown before starting more, and scales to zero when idle" do
    waiting(2)
    travel 6.minutes
    expect(scale!.to).to eq(2)

    waiting(4)
    WorkItem.update_all(updated_at: 10.minutes.ago)
    travel 1.minute
    expect(scale!.to).to eq(3)
    expect(provisioner.count).to eq(2) # cooling down

    travel 3.minutes
    scale!
    expect(provisioner.count).to eq(3)

    WorkItem.update_all(status: "completed")
    expect(scale!.to).to eq(0)
    expect(provisioner.count).to eq(0)
  end

  it "keeps workers that still hold leases" do
    provisioner.count = 2
    burst = Worker.issue!(name: "burst-1", kind: "burst").first
    waiting(1)
    WorkItem.update_all(status: "leased", lease_owner_id: burst.id, lease_token: "t", lease_expires_at: 1.minute.from_now)
    expect(scale!.to).to eq(2)
  end

  it "records a provisioner failure and tries again next time" do
    waiting(2)
    travel 6.minutes
    provisioner.fail_with = "launcher answered 500"
    scale!
    expect(BurstScaleEvent.last.error).to eq("launcher answered 500")
    provisioner.fail_with = nil
    expect { scale! }.to change { provisioner.count }.from(0).to(2)
  end
end
