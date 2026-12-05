module PipelineHelpers
  def stub_public_dns
    allow(MediaEngine::SourceUrl).to receive(:resolve).and_return([ "93.184.216.34" ])
  end

  def default_features
    { "ladder" => { "max_height" => 720, "first_rung" => 360 }, "thumbnails" => true, "audio_artifact" => false }
  end

  def start_video(tenant: create(:tenant), **attributes)
    video = create(:video, tenant: tenant, status: "processing", **attributes)
    Pipeline::Coordinator.start_run!(video, features: default_features)
    video.reload
  end

  def fetch_result(fixture = "h264_1080p", bytes: 1_660_022)
    { "bytes" => bytes, "sha256" => "a" * 64, "probe" => probe_fixture(fixture),
      "metrics" => { "fetch_seconds" => 1.5, "probe_seconds" => 0.2 } }
  end

  def encode_result(rung = "360p")
    height = rung.to_i
    { "rendition" => { "width" => (height * 16 / 9.0).round, "height" => height, "codec" => "h264", "codecs" => "avc1.64001e,mp4a.40.2",
                       "peak_bandwidth" => height * 2_600, "average_bandwidth" => height * 2_000, "frame_rate" => 30.0,
                       "bytes" => 600_000, "segment_count" => 2, "playlist_path" => "hls/#{rung}/index.m3u8" },
      "metrics" => { "encode_seconds" => 2.0, "speed_ratio" => 4.0 } }
  end

  def claim!(worker, capabilities = [])
    Pipeline::Coordinator.claim(worker, capabilities)
  end

  def stub_storage
    storage = instance_double(MediaEngine::Storage, put: true, delete: true, delete_prefix: true)
    allow(MediaEngine::Storage).to receive(:default).and_return(storage)
    storage
  end
end

RSpec.configure { |config| config.include PipelineHelpers }
