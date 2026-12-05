module Videos
  # Resolves a request's features against tenant defaults (build spec: "API v1").
  # No transcript key means no transcription.
  module Features
    module_function

    def resolve(tenant, requested)
      requested = requested.respond_to?(:to_unsafe_h) ? requested.to_unsafe_h : (requested || {})
      raise invalid("features must be an object") unless requested.is_a?(Hash)

      requested = requested.deep_stringify_keys
      config = tenant.effective_config
      ladder = { "max_height" => config["max_height"], "first_rung" => config["first_rung"] }
        .merge((requested["ladder"] || {}).slice("max_height", "first_rung"))
        .transform_values(&:to_i)
      validate_ladder!(ladder)

      features = {
        "ladder" => ladder,
        "thumbnails" => requested.fetch("thumbnails", config.fetch("thumbnails", true)) == true,
        "audio_artifact" => requested.fetch("audio_artifact", config.fetch("audio_artifact", false)) == true
      }
      if requested.key?("transcript") && requested["transcript"]
        transcript = requested["transcript"].is_a?(Hash) ? requested["transcript"] : {}
        language = transcript.fetch("language", "auto").to_s
        raise invalid("features.transcript.language must be auto or a code such as en") unless language.match?(/\A(auto|[a-z]{2,3})\z/)

        features["transcript"] = {
          "language" => language,
          "prompt" => transcript["prompt"].to_s.truncate(1000).presence,
          "word_timestamps" => transcript["word_timestamps"] == true
        }.compact
      end
      features
    end

    def validate_ladder!(ladder)
      heights = Create::LADDER_HEIGHTS
      unless heights.include?(ladder["max_height"])
        raise invalid("features.ladder.max_height must be one of #{heights.sort.join(", ")}")
      end
      unless heights.include?(ladder["first_rung"]) && ladder["first_rung"] <= ladder["max_height"]
        raise invalid("features.ladder.first_rung must be a rung height no larger than max_height")
      end
    end

    def invalid(message)
      ErrorRendering::ApiError.new(status: :unprocessable_content, code: "invalid_request", message: message)
    end
  end
end
