module StreamCompat
  # Stream's generated captions, made by the engine's own transcribe stage on the run
  # viewers see. A run has one transcript, so a video has captions in one language.
  #
  # Stream's statuses: inprogress while the transcribe item waits or runs, ready once the
  # WebVTT file is stored, error when it failed. Asking again after an error starts over.
  class Captions
    LANGUAGE = /\A[a-z]{2,3}\z/
    NAMES = {
      "de" => "German", "en" => "English", "es" => "Spanish", "fr" => "French", "ht" => "Haitian Creole",
      "it" => "Italian", "ja" => "Japanese", "ko" => "Korean", "nl" => "Dutch", "pl" => "Polish",
      "pt" => "Portuguese", "ru" => "Russian", "uk" => "Ukrainian", "zh" => "Chinese"
    }.freeze
    # Not in Stream's caption object: added on errors so the app can say why. Cloudflare never
    # sends these, so a client written for Stream keeps working.
    ERROR_REASONS = {
      "no_audio" => "The video has no sound to transcribe.",
      "source_expired" => "The original file was no longer available: its link expired before captions were made.",
      "source_unreachable" => "The original file could not be downloaded to make captions.",
      "transcribe_failed" => "Speech recognition failed on this video.",
      "stage_timeout" => "Making captions took longer than allowed."
    }.freeze
    UNKNOWN_REASON = "Captions could not be made.".freeze
    STATUSES = { "pending" => "inprogress", "running" => "inprogress", "succeeded" => "ready", "failed" => "error" }.freeze

    class Refused < StandardError; end

    def initialize(video)
      @video = video
      @run = Playback::Index.run_for(video)
    end

    # Stream's caption objects: none, or one.
    def list
      caption = current
      caption ? [ caption ] : []
    end

    def find(language)
      list.find { |caption| caption[:language] == language }
    end

    # Starts a transcript in this language unless one is ready or on its way.
    def generate(language)
      raise Refused, "The language must be a code such as en" unless language.to_s.match?(LANGUAGE)
      raise Refused, "The video can not be played yet" unless @run

      @run.with_lock do
        existing = current
        if existing.nil? && @run.transcript_status.in?(%w[pending running])
          # Transcribing at upload in a language not known yet: wait for it.
        elsif existing.nil? || existing[:status] == "error"
          start(language)
        elsif existing[:language] != language
          raise Refused, mismatch(existing[:language], language)
        end
      end
      current || caption(language, STATUSES.fetch(@run.transcript_status, "error"))
    end

    # The WebVTT text, or nil until it is ready.
    def vtt(language)
      return unless find(language)&.dig(:status) == "ready"

      artifact = @run.artifacts.find_by(kind: "transcript_vtt")
      MediaEngine::Storage.default.get("#{@run.output_prefix}#{artifact.path}")
    end

    private

    def current
      return unless @run && (status = STATUSES[@run.transcript_status])

      transcript = @run.features["transcript"] || {}
      language = transcript["language"] == "auto" ? transcript["detected_language"] : transcript["language"]
      return unless language
      status = "error" if status == "ready" && !@run.artifacts.exists?(kind: "transcript_vtt")
      return caption(language, status) unless status == "error"

      code = error_code
      caption(language, "error").merge(errorReasonCode: code, errorReasonText: ERROR_REASONS.fetch(code, UNKNOWN_REASON))
    end

    def error_code
      return "no_audio" if @video.has_audio == false

      item = @run.work_items.find_by(stage: "transcribe", status: "failed")
      ERROR_REASONS.key?(item&.last_error_code) ? item.last_error_code : "unknown"
    end

    # IGLESIUM shows this text as the reason its transcription step failed, so it names the
    # languages and starts with a fixed code a program can match.
    def mismatch(have, wanted)
      if (@run.features["transcript"] || {})["language"] == "auto"
        "caption_language_mismatch: The speech in this video was detected as #{name(have)} (#{have}), " \
          "but captions were requested in #{name(wanted)} (#{wanted}). Set the video's language to " \
          "#{name(have)}, or upload a video spoken in #{name(wanted)}."
      else
        "caption_language_taken: This video already has captions in #{name(have)} (#{have}). " \
          "The engine makes captions in one language per video, so #{name(wanted)} (#{wanted}) can not be added."
      end
    end

    def name(language)
      NAMES.fetch(language, language)
    end

    def caption(language, status)
      { language: language, label: "#{name(language)} (auto-generated)", generated: true, status: status }
    end

    def start(language)
      transcript = { "language" => language }
      @run.update!(features: @run.features.merge("transcript" => transcript), transcript_status: "pending")
      return Pipeline::Stages.transcript_failed(@run, "no_audio") if @video.has_audio == false

      source = { "bytes" => @run.source_bytes, "sha256" => @run.source_sha256 }
      Pipeline::Stages.create_transcribe_item(@run, transcript, @video.duration_seconds, source)
    end
  end
end
