require "rails_helper"

RSpec.describe Playback do
  let(:storage) { stub_storage }
  let(:video) { start_video }
  let(:run) { video.current_run }

  it "mints tokens the edge Worker accepts (the same example is in its tests)" do
    allow(Playback::Token).to receive(:secret).and_return("vector-secret")
    example = [ instance_double(Video, public_id: "vid_1"), instance_double(ProcessingRun, public_id: "run_1") ]
    expect(Playback::Token.mint(*example, Time.at(4_102_444_800))).to eq("4102444800.ZQyWyqlevjrJVOoRrc2lzRRL81xYX9I9AspAuou2pQs")
  end

  it "signs with the first secret" do
    expect(Playback::Token.secret).to eq("test-secret")
  end

  describe Playback::Index do
    it "has nothing to say before a rung is playable" do
      storage
      described_class.write(video)
      expect(storage).not_to have_received(:put)
    end

    it "points at the run viewers see, not at one that is still encoding" do
      storage
      video.update!(height: 1080, duration_seconds: 20)
      run.update!(first_playable_at: Time.current)
      create(:work_item, run: run, stage: "encode", rung: "360p", status: "completed", result: { "rendition" => { "segment_count" => 4 } })
      Pipeline::Coordinator.start_run!(video, features: default_features, kind: "reprocess")
      described_class.write(video)

      body = { video_id: video.public_id, tenant_id: video.tenant.public_id, run_id: run.public_id, visibility: "public",
               height: 1080, duration: 20.0, segment_seconds: 5.0 }.to_json
      [ "#{video.public_id}.json", "uid/#{video.compat_uid}.json" ].each do |name|
        expect(storage).to have_received(:put).with("video-engine/index/#{name}", body, cache_control: "public, max-age=30")
      end
    end
  end
end
