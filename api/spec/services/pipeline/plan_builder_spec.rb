require "rails_helper"

RSpec.describe Pipeline::PlanBuilder do
  def plan(fixture, max_height: 720, first_rung: 360)
    described_class.build(media_fixture(fixture), { "ladder" => { "max_height" => max_height, "first_rung" => first_rung } })
  end

  it "produces rungs at or below the source and max_height, first rung first" do
    result = plan("h264_1080p")
    expect(result["rungs"].map { |r| r["name"] }).to eq(%w[360p 720p 480p])
    expect(result["rungs"].first).to include("first" => true, "width" => 640, "height" => 360, "crf" => 24, "maxrate_k" => 800, "bufsize_k" => 1600, "audio_k" => 64)
    expect(result["segment_seconds"]).to eq(6)
  end

  it "includes 1080p when allowed and the source is tall enough" do
    expect(plan("h264_1080p", max_height: 1080)["rungs"].map { |r| r["name"] }).to eq(%w[360p 1080p 720p 480p])
  end

  it "never upscales" do
    expect(plan("h264_720p_2997", max_height: 1080)["rungs"].map { |r| r["name"] }).to eq(%w[360p 720p 480p])
  end

  it "gives a source under 360 lines one rung at its own height" do
    rungs = plan("small_240p")["rungs"]
    expect(rungs.size).to eq(1)
    expect(rungs.first).to include("name" => "240p", "height" => 240, "width" => 426, "first" => true)
  end

  it "keeps portrait aspect for rotated phone video" do
    rung = plan("rotated_90")["rungs"].first
    expect([ rung["width"], rung["height"] ]).to eq([ 202, 360 ])
  end

  it "maps frame rates to the nearest of 24, 25 and 30, capped at 30" do
    expect(plan("h264_720p_2997")["frame_rate"]).to eq(30)
    expect(plan("interlaced_1080i")["frame_rate"]).to eq(25)
    media = media_fixture("h264_1080p")
    allow(media).to receive(:frame_rate).and_return(59.94)
    expect(described_class.build(media, { "ladder" => { "max_height" => 720, "first_rung" => 360 } })["frame_rate"]).to eq(30)
    allow(media).to receive(:frame_rate).and_return(23.976)
    expect(described_class.build(media, { "ladder" => { "max_height" => 720, "first_rung" => 360 } })["frame_rate"]).to eq(24)
  end

  it "turns on deinterlacing and tone mapping only when the probe calls for them" do
    expect(plan("h264_1080p")["filters"]).to include("deinterlace" => false, "tonemap_hdr" => false)
    expect(plan("interlaced_1080i")["filters"]["deinterlace"]).to be(true)
    expect(plan("hdr_pq_1080p")["filters"]["tonemap_hdr"]).to be(true)
  end

  it "records whether there is audio" do
    expect(plan("no_audio_720p")["has_audio"]).to be(false)
  end

  it "plans one audio rung for audio-only sources" do
    expect(plan("audio_only")["rungs"]).to eq([ described_class::AUDIO_RUNG ])
  end

  describe "copying the source into a rung" do
    def remuxed(fixture, cuts: [ 6.0 ], **overrides)
      probe = probe_fixture(fixture)
      probe["streams"].find { |s| s["codec_type"] == "video" }.merge!(overrides.stringify_keys)
      result = described_class.build(Pipeline::MediaInfo.from_ffprobe(probe), { "ladder" => { "max_height" => 720, "first_rung" => 360 } },
                                     segment_cuts: cuts)
      [ result["rungs"].select { |r| r["remux"] }.map { |r| r["name"] }, result["segment_cuts"] ]
    end

    it "copies only the rung the source already matches" do
      expect(remuxed("h264_720p_2997")).to eq([ %w[720p], [ 6.0 ] ])
      expect(remuxed("h264_1080p")).to eq([ [], nil ]) # 1080p is above max_height
    end

    it "encodes when the worker found no usable keyframes, or the source does not qualify" do
      expect(remuxed("h264_720p_2997", cuts: nil)).to eq([ [], nil ])
      [ { profile: "High 10" }, { pix_fmt: "yuv422p" }, { bit_rate: "20000000" }, { color_space: "smpte170m" },
        { sample_aspect_ratio: "4:3" }, { codec_name: "hevc" }, { avg_frame_rate: "60/1", r_frame_rate: "60/1" } ].each do |change|
        expect(remuxed("h264_720p_2997", **change)).to eq([ [], nil ]), "expected an encode for #{change}"
      end
    end
  end
end
