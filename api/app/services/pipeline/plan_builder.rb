module Pipeline
  # Builds the encode plan from probed media and the request's features
  # (build spec: "Encoding spec"). The plan is stored on the run, and each rung
  # becomes an encode work item.
  class PlanBuilder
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

    # What an audio-only source gets instead of the ladder.
    AUDIO_RUNG = { "name" => "audio", "audio_k" => 128, "first" => true }.freeze

    # segment_cuts come from the worker when the source's keyframes allow its video
    # to be copied (tenant flag remux_fast_path).
    def self.build(media_info, features, segment_cuts: nil)
      new(media_info, features, segment_cuts).build
    end

    def initialize(media_info, features, segment_cuts)
      @media = media_info
      @segment_cuts = segment_cuts
      @ladder = (features["ladder"] || {}).stringify_keys
    end

    def build
      rungs = @media.kind == "audio" ? [ AUDIO_RUNG ] : select_rungs
      {
        "version" => 1,
        "segment_seconds" => SEGMENT_SECONDS,
        "frame_rate" => target_frame_rate,
        "filters" => filters,
        "has_audio" => @media.has_audio?,
        # Encoded rungs use the copied rung's cut points, so all segments line up.
        "segment_cuts" => (@segment_cuts if rungs.any? { |rung| rung["remux"] }),
        "rungs" => rungs
      }.compact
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
      width = even(@media.width * height.to_f / @media.height)
      spec.merge("width" => width, "bufsize_k" => spec["maxrate_k"] * 2, "first" => first,
                 "remux" => remux?(spec, width))
    end

    # The source is this rung already: same size, and no heavier than an encode.
    def remux?(spec, width)
      !@segment_cuts.nil? && @media.copyable_video? && [ @media.width, @media.height ] == [ width, spec["height"] ] &&
        @media.video_bit_rate.to_i.between?(1, spec["vt_max_k"] * 1000)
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
