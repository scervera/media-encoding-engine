module Pipeline
  # Builds the encode plan from probed media and the request's features
  # (build spec: "Encoding spec"). The plan is stored on the run, and each rung
  # becomes an encode work item.
  class PlanBuilder
    class UnsupportedMedia < StandardError; end

    SEGMENT_SECONDS = 6
    TARGET_FRAME_RATES = [ 24, 25, 30 ].freeze

    # Rung table from the spec. x264 uses CRF with a cap; VideoToolbox uses a
    # target and a maximum (hardware encoders do not support CRF).
    RUNGS = [
      { "name" => "1080p", "height" => 1080, "crf" => 23, "maxrate_k" => 5000, "vt_target_k" => 5000, "vt_max_k" => 7000, "audio_k" => 128 },
      { "name" => "720p",  "height" => 720,  "crf" => 23, "maxrate_k" => 2800, "vt_target_k" => 3000, "vt_max_k" => 4200, "audio_k" => 128 },
      { "name" => "480p",  "height" => 480,  "crf" => 23, "maxrate_k" => 1400, "vt_target_k" => 1500, "vt_max_k" => 2200, "audio_k" => 96 },
      { "name" => "360p",  "height" => 360,  "crf" => 24, "maxrate_k" => 800,  "vt_target_k" => 800,  "vt_max_k" => 1200, "audio_k" => 64 }
    ].freeze

    def self.build(media_info, features)
      new(media_info, features).build
    end

    def initialize(media_info, features)
      @media = media_info
      @ladder = (features["ladder"] || {}).stringify_keys
    end

    def build
      raise UnsupportedMedia, "audio-only sources are supported from M3" if @media.kind == "audio"

      rungs = select_rungs
      {
        "version" => 1,
        "segment_seconds" => SEGMENT_SECONDS,
        "frame_rate" => target_frame_rate,
        "filters" => filters,
        "has_audio" => @media.has_audio?,
        "rungs" => rungs
      }
    end

    private

    def max_height = @ladder.fetch("max_height").to_i
    def first_rung_height = @ladder.fetch("first_rung").to_i

    # Rungs at or below both the source height and max_height. The first rung
    # (encoded first, for fast playback) comes first, then the rest, largest first.
    # A source under 360 pixels tall gets one rung at its own height.
    def select_rungs
      source_height = @media.height
      if source_height < RUNGS.last["height"]
        height = even(source_height)
        return [ rung(RUNGS.last.merge("name" => "#{height}p", "height" => height), first: true) ]
      end

      eligible = RUNGS.select { |r| r["height"] <= source_height && r["height"] <= max_height }
      eligible = [ RUNGS.last ] if eligible.empty?
      first = eligible.find { |r| r["height"] == first_rung_height } || eligible.min_by { |r| r["height"] }
      ordered = [ first ] + (eligible - [ first ]).sort_by { |r| -r["height"] }
      ordered.each_with_index.map { |r, index| rung(r, first: index.zero?) }
    end

    def rung(spec, first:)
      height = spec["height"]
      spec.merge(
        "width" => even(@media.width * height.to_f / @media.height),
        "bufsize_k" => spec["maxrate_k"] * 2,
        "first" => first
      )
    end

    # Nearest of 24, 25 and 30, capped at 30.
    def target_frame_rate
      source = @media.frame_rate || 30
      TARGET_FRAME_RATES.min_by { |rate| [ (rate - source).abs, -rate ] }
    end

    def filters
      {
        "deinterlace" => @media.interlaced?,
        "tonemap_hdr" => @media.hdr?,
        "rotation" => @media.rotation,
        "constant_frame_rate" => true
      }
    end

    # Nearest even number, as ffmpeg's scale=-2 computes it (H.264 needs even sizes).
    def even(value)
      (value / 2.0).round * 2
    end
  end
end
