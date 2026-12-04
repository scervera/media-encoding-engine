require "rails_helper"

RSpec.describe Pipeline::MediaInfo do
  it "reads an ordinary 1080p file" do
    media = media_fixture("h264_1080p")
    expect(media.to_h).to include("kind" => "video", "width" => 1920, "height" => 1080, "frame_rate" => 30.0,
      "variable_frame_rate" => false, "interlaced" => false, "hdr" => false, "has_audio" => true, "video_codec" => "h264")
    expect(media.duration).to be_within(0.2).of(8)
  end

  it "applies rotation metadata to the display size" do
    media = media_fixture("rotated_90")
    expect(media.rotation).to eq(90)
    expect([ media.width, media.height ]).to eq([ 720, 1280 ])
  end

  it "detects variable frame rate, interlacing and HDR" do
    expect(media_fixture("vfr_phone").variable_frame_rate?).to be(true)
    expect(media_fixture("interlaced_1080i").interlaced?).to be(true)
    expect(media_fixture("hdr_pq_1080p").hdr?).to be(true)
    expect(media_fixture("h264_720p_2997").frame_rate).to be_within(0.01).of(29.97)
  end

  it "handles files without audio, and audio-only files" do
    expect(media_fixture("no_audio_720p").has_audio?).to be(false)
    audio = media_fixture("audio_only")
    expect(audio.kind).to eq("audio")
    expect(audio.width).to be_nil
  end

  it "rejects files with no streams or no duration" do
    expect { described_class.from_ffprobe("streams" => [], "format" => {}) }
      .to raise_error(described_class::InvalidMedia)
  end
end
