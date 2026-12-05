require "rails_helper"

RSpec.describe Pipeline::MasterPlaylist do
  it "lists rungs by bandwidth with values from the encoded output" do
    renditions = [
      Rendition.new(name: "360p", width: 640, height: 360, peak_bandwidth: 900_000, average_bandwidth: 700_000,
                    frame_rate: 30, codecs: "avc1.64001e,mp4a.40.2"),
      Rendition.new(name: "720p", width: 1280, height: 720, peak_bandwidth: 3_100_000, average_bandwidth: 2_500_000,
                    frame_rate: 30, codecs: "avc1.64001f,mp4a.40.2")
    ]
    expect(described_class.render(renditions)).to eq(<<~M3U8)
      #EXTM3U
      #EXT-X-VERSION:7
      #EXT-X-INDEPENDENT-SEGMENTS
      #EXT-X-STREAM-INF:BANDWIDTH=3100000,AVERAGE-BANDWIDTH=2500000,RESOLUTION=1280x720,FRAME-RATE=30.000,CODECS="avc1.64001f,mp4a.40.2"
      720p/index.m3u8
      #EXT-X-STREAM-INF:BANDWIDTH=900000,AVERAGE-BANDWIDTH=700000,RESOLUTION=640x360,FRAME-RATE=30.000,CODECS="avc1.64001e,mp4a.40.2"
      360p/index.m3u8
    M3U8
  end

  it "leaves out size and frame rate for audio" do
    audio = Rendition.new(name: "audio", peak_bandwidth: 140_000, average_bandwidth: 130_000, codecs: "mp4a.40.2")
    expect(described_class.render([ audio ])).to include(
      %(#EXT-X-STREAM-INF:BANDWIDTH=140000,AVERAGE-BANDWIDTH=130000,CODECS="mp4a.40.2"\naudio/index.m3u8)
    )
  end
end
