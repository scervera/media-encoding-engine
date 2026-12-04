require "rails_helper"

RSpec.describe Pipeline::PlanBuilder do
  def plan(fixture, max_height: 720, first_rung: 360)
    described_class.build(media_fixture(fixture), "ladder" => { "max_height" => max_height, "first_rung" => first_rung })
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
    expect(described_class.build(media, "ladder" => { "max_height" => 720, "first_rung" => 360 })["frame_rate"]).to eq(30)
    allow(media).to receive(:frame_rate).and_return(23.976)
    expect(described_class.build(media, "ladder" => { "max_height" => 720, "first_rung" => 360 })["frame_rate"]).to eq(24)
  end

  it "turns on deinterlacing and tone mapping only when the probe calls for them" do
    expect(plan("h264_1080p")["filters"]).to include("deinterlace" => false, "tonemap_hdr" => false)
    expect(plan("interlaced_1080i")["filters"]["deinterlace"]).to be(true)
    expect(plan("hdr_pq_1080p")["filters"]["tonemap_hdr"]).to be(true)
  end

  it "records whether there is audio" do
    expect(plan("no_audio_720p")["has_audio"]).to be(false)
  end

  it "defers audio-only sources to M3" do
    expect { plan("audio_only") }.to raise_error(described_class::UnsupportedMedia)
  end
end
