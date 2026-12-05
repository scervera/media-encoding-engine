module Pipeline
  # Normalizes ffprobe JSON (-show_format -show_streams) into the facts the plan
  # builder needs. Raises InvalidMedia when the file has nothing playable.
  class MediaInfo
    class InvalidMedia < StandardError; end

    HDR_TRANSFERS = %w[smpte2084 arib-std-b67].freeze
    PROGRESSIVE_FIELD_ORDERS = [ nil, "", "progressive", "unknown" ].freeze

    attr_reader :raw

    def self.from_ffprobe(probe)
      new(probe.deep_stringify_keys)
    end

    def initialize(probe)
      @raw = probe
      @streams = Array(probe["streams"])
      @format = probe["format"] || {}
      raise InvalidMedia, "no audio or video streams" if video_stream.nil? && audio_stream.nil?
      raise InvalidMedia, "unknown duration" unless duration&.positive?
    end

    def video_stream
      @video_stream ||= @streams.find do |stream|
        stream["codec_type"] == "video" && stream.dig("disposition", "attached_pic").to_i.zero?
      end
    end

    def audio_stream
      @audio_stream ||= @streams.find { |stream| stream["codec_type"] == "audio" }
    end

    def kind = video_stream ? "video" : "audio"
    def has_audio? = !audio_stream.nil?

    def duration
      value = @format["duration"] || video_stream&.dig("duration") || audio_stream&.dig("duration")
      value&.to_f
    end

    def rotation
      return 0 unless video_stream

      side = Array(video_stream["side_data_list"]).find { |data| data.key?("rotation") }
      degrees = side ? side["rotation"].to_i : video_stream.dig("tags", "rotate").to_i
      degrees % 360
    end

    # Display dimensions, after rotation metadata is applied.
    def width
      return nil unless video_stream

      rotated? ? video_stream["height"].to_i : video_stream["width"].to_i
    end

    def height
      return nil unless video_stream

      rotated? ? video_stream["width"].to_i : video_stream["height"].to_i
    end

    def rotated? = [ 90, 270 ].include?(rotation)

    def frame_rate
      parse_rate(video_stream&.dig("avg_frame_rate")) || parse_rate(video_stream&.dig("r_frame_rate"))
    end

    # Variable frame rate when the average and the nominal rate disagree noticeably.
    def variable_frame_rate?
      average = parse_rate(video_stream&.dig("avg_frame_rate"))
      nominal = parse_rate(video_stream&.dig("r_frame_rate"))
      return false unless average && nominal

      (average - nominal).abs > 0.01 * nominal
    end

    def interlaced?
      !PROGRESSIVE_FIELD_ORDERS.include?(video_stream&.dig("field_order"))
    end

    def hdr?
      HDR_TRANSFERS.include?(video_stream&.dig("color_transfer"))
    end

    # Whether the video can go into a rung as it is, without encoding. The worker
    # checks keyframe spacing and the plan builder checks size and bitrate.
    def copyable_video?
      return false unless video_stream && video_stream["codec_name"] == "h264"

      %w[High Main].include?(video_stream["profile"]) && video_stream["pix_fmt"] == "yuv420p" &&
        frame_rate.to_f.between?(1, 30.01) && !variable_frame_rate? && !interlaced? && rotation.zero? && !hdr? &&
        [ nil, "0:1", "1:1" ].include?(video_stream["sample_aspect_ratio"]) &&
        [ nil, "unknown", "bt709" ].include?(video_stream["color_space"])
    end

    def video_bit_rate
      (video_stream&.dig("bit_rate") || @format["bit_rate"])&.to_i
    end

    def to_h
      {
        "kind" => kind,
        "duration" => duration,
        "width" => width,
        "height" => height,
        "rotation" => rotation,
        "frame_rate" => frame_rate&.round(3),
        "variable_frame_rate" => variable_frame_rate?,
        "interlaced" => interlaced?,
        "hdr" => hdr?,
        "video_codec" => video_stream&.dig("codec_name"),
        "pix_fmt" => video_stream&.dig("pix_fmt"),
        "has_audio" => has_audio?,
        "audio_codec" => audio_stream&.dig("codec_name"),
        "audio_channels" => audio_stream&.dig("channels"),
        "format" => @format["format_name"],
        "bit_rate" => @format["bit_rate"]&.to_i
      }
    end

    private

    def parse_rate(value)
      return nil if value.blank?

      numerator, denominator = value.to_s.split("/").map(&:to_f)
      denominator = 1.0 if denominator.nil?
      return nil if denominator.zero? || numerator.zero?

      numerator / denominator
    end
  end
end
