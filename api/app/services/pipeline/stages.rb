module Pipeline
  # What happens on the control plane when a worker completes an item.
  module Stages
    module_function

    def handle_completion(item, result)
      return if item.run.reload.status == "canceled" # the video was deleted meanwhile

      case item.stage
      when "fetch" then fetched(item, result)
      when "encode" then encoded(item, result)
      when "assets", "audio", "frame" then assets_written(item, result)
      when "transcribe" then transcribed(item, result)
      end
    end

    # The source is on the worker and probed: record media info, check limits,
    # build the plan and create one encode item per rung.
    def fetched(item, result)
      run = item.run
      video = run.video
      config = run.tenant.effective_config

      begin
        media = MediaInfo.from_ffprobe(result.fetch("probe"))
      rescue MediaInfo::InvalidMedia, KeyError => error
        return Coordinator.fail_run!(run, "invalid_media", error.message)
      end

      bytes = result["bytes"].to_i
      if bytes > config["max_source_bytes"].to_i || media.duration > config["max_duration_seconds"].to_f
        return Coordinator.fail_run!(run, "source_too_large", "#{bytes} bytes, #{media.duration.round}s")
      end

      info = media.to_h
      video.update!(media_info: info, duration_seconds: media.duration, width: media.width, height: media.height,
                    has_audio: media.has_audio?, kind: media.kind)
      run.update!(source_bytes: bytes, source_sha256: result["sha256"])
      record_probe_stage(run, result)

      plan = PlanBuilder.build(media, run.features, segment_cuts: result["segment_cuts"])
      run.update!(plan: plan)
      source = { "bytes" => bytes, "sha256" => result["sha256"] }

      timeout = [ 2.hours.to_i, (3 * media.duration).ceil ].max
      plan["rungs"].each do |rung|
        Coordinator.create_item!(
          run, "encode",
          rung: rung["name"],
          priority: encode_priority(rung),
          payload: {
            "rung" => rung,
            "segment_seconds" => plan["segment_seconds"],
            "frame_rate" => plan["frame_rate"],
            "filters" => plan["filters"],
            "segment_cuts" => plan["segment_cuts"],
            "has_audio" => plan["has_audio"],
            "output_prefix" => "#{run.output_prefix}hls/#{rung["name"]}/",
            "source" => source,
            "timeout_seconds" => timeout
          }.compact
        )
      end
      create_audio_items(run, media, source)
      return unless media.kind == "video" && run.features["thumbnails"]

      Coordinator.create_item!(run, "assets", payload: {
        "width" => media.width, "height" => media.height, "filters" => plan["filters"],
        "output_prefix" => run.output_prefix, "source" => source, "timeout_seconds" => 10.minutes.to_i
      })
    end

    # The listening copy and the transcript, when requested.
    def create_audio_items(run, media, source)
      common = { "output_prefix" => run.output_prefix, "source" => source }
      if run.features["audio_artifact"] && media.has_audio?
        Coordinator.create_item!(run, "audio", payload: common.merge("timeout_seconds" => 10.minutes.to_i))
      end
      return unless (transcript = run.features["transcript"])
      return transcript_failed(run, "no_audio") unless media.has_audio?

      create_transcribe_item(run, transcript, media.duration, source)
    end

    # Also used after the run, when captions are asked for later (StreamCompat::Captions).
    # A run has one transcribe item: asking again after it ended starts that one over.
    def create_transcribe_item(run, transcript, duration, source)
      payload = transcript.merge(
        "output_prefix" => run.output_prefix, "source" => source,
        "timeout_seconds" => [ 15.minutes.to_i, (2 * duration.to_f).ceil ].max
      )
      item = run.work_items.find_by(stage: "transcribe", rung: "")
      return Coordinator.create_item!(run, "transcribe", payload: payload) unless item

      item.update!(payload: payload, status: "available", attempts: 0, available_at: nil, result: {},
                   last_error_code: nil, last_error: nil, lease_owner_id: nil, lease_token: nil, lease_expires_at: nil)
      Coordinator.stage_run_for(item).update!(status: "pending", progress: 0, attempts: 0, error: nil,
                                              started_at: nil, finished_at: nil)
      item
    end

    def transcribed(item, result)
      detected = result.dig("transcript", "language")
      features = item.run.features
      features = features.deep_merge("transcript" => { "detected_language" => detected }) if detected && features["transcript"]
      item.run.update!(transcript_status: "succeeded", features: features)
      assets_written(item, result)
      Webhooks::Emit.call("video.transcript.ready", item.run, result.fetch("transcript").slice("language", "model", "duration_seconds"))
    end

    # The video is unaffected.
    def transcript_failed(run, error_code)
      run.update!(transcript_status: "failed")
      Webhooks::Emit.call("video.transcript.failed", run, "error_code" => error_code)
    end

    def encode_priority(rung)
      return Coordinator::REMUX_PRIORITY if rung["remux"]

      Coordinator::FIRST_RUNG_PRIORITY if rung["first"]
    end

    # Files are uploaded: record them.
    def assets_written(item, result)
      run = item.run
      Array(result["assets"]).each do |asset|
        path = asset.fetch("path")
        Artifact.find_or_initialize_by(run: run, path: path).update!(
          tenant: run.tenant, video: run.video, kind: asset.fetch("kind"), bytes: asset["bytes"],
          content_type: MediaEngine::Storage.headers_for(path)[:content_type], metadata: asset["metadata"] || {}
        )
      end
      FinalizeRunJob.perform_later(run.id)
    end

    # A rung's segments and playlist are uploaded: record the rendition and
    # rebuild the master playlist.
    def encoded(item, result)
      run = item.run
      data = result.fetch("rendition")
      rendition = Rendition.find_or_initialize_by(run: run, name: item.rung)
      rendition.update!(
        tenant: run.tenant, video: run.video,
        width: data["width"], height: data["height"], codec: data["codec"], codecs: data["codecs"],
        video_bitrate: data["video_bitrate"], average_bandwidth: data["average_bandwidth"],
        peak_bandwidth: data["peak_bandwidth"], frame_rate: data["frame_rate"], bytes: data["bytes"],
        playlist_path: data["playlist_path"], published_at: Time.current
      )
      PublishRunJob.perform_later(run.id)
    end

    # fetch and probe run in one work item (both need the source on the same
    # worker's disk); record them as separate stages for the timeline.
    def record_probe_stage(run, result)
      metrics = result["metrics"] || {}
      StageRun.find_or_create_by!(tenant: run.tenant, run: run, stage: "probe", rung: "").update!(
        status: "succeeded", progress: 100, attempts: 1, finished_at: Time.current,
        started_at: metrics["probe_seconds"] ? metrics["probe_seconds"].to_f.seconds.ago : Time.current,
        metrics: metrics.slice("probe_seconds")
      )
    end
  end
end
