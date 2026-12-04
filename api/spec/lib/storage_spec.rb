require "rails_helper"

RSpec.describe MediaEngine::Storage do
  describe ".headers_for" do
    it "follows the spec's Content-Type and Cache-Control table" do
      expect(described_class.headers_for("x/hls/master.m3u8"))
        .to eq(content_type: "application/vnd.apple.mpegurl", cache_control: "public, max-age=30")
      expect(described_class.headers_for("x/hls/master.m3u8", ready: true)[:cache_control]).to eq("public, max-age=300")
      expect(described_class.headers_for("x/hls/720p/index.m3u8")[:cache_control]).to eq("public, max-age=300")
      expect(described_class.headers_for("x/hls/720p/seg_00001.m4s")).to eq(content_type: "video/mp4", cache_control: described_class::IMMUTABLE)
      expect(described_class.headers_for("x/hls/720p/init.mp4")[:content_type]).to eq("video/mp4")
      expect(described_class.headers_for("x/poster.jpg")[:content_type]).to eq("image/jpeg")
      expect(described_class.headers_for("x/transcript/transcript.vtt")[:content_type]).to eq("text/vtt")
      expect(described_class.headers_for("x/audio/audio.m4a")[:content_type]).to eq("audio/mp4")
      expect(described_class.headers_for("x/transcript/transcript.json")[:content_type]).to eq("application/json")
    end
  end

  it "sets both headers on upload" do
    client = Aws::S3::Client.new(stub_responses: true)
    storage = described_class.new(bucket: "out", client: client)
    storage.put("p/hls/master.m3u8", "#EXTM3U")
    request = client.api_requests.last
    expect(request[:params]).to include(bucket: "out", key: "p/hls/master.m3u8",
      content_type: "application/vnd.apple.mpegurl", cache_control: "public, max-age=30")
  end

  it "reports missing objects" do
    client = Aws::S3::Client.new(stub_responses: { head_object: "NotFound" })
    expect(described_class.new(bucket: "out", client: client).exists?("nope")).to be(false)
  end
end
