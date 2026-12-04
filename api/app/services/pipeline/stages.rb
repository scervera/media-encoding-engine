module Pipeline
  # What happens on the control plane when a worker completes an item.
  module Stages
    module_function

    def handle_completion(item, result)
      case item.stage
      when "fetch" then fetched(item, result)
      when "encode" then encoded(item, result)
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

      begin
        plan = PlanBuilder.build(media, run.features)
      rescue PlanBuilder::UnsupportedMedia => error
        return Coordinator.fail_run!(run, "invalid_media", error.message)
      end
      plan["rungs"] = plan["rungs"].first(Coordinator.max_rungs)
      run.update!(plan: plan)

      timeout = [ 2.hours.to_i, (3 * media.duration).ceil ].max
      plan["rungs"].each do |rung|
        Coordinator.create_item!(
          run, "encode",
          rung: rung["name"],
          priority: rung["first"] ? Coordinator::FIRST_RUNG_PRIORITY : nil,
          payload: {
            "rung" => rung,
            "segment_seconds" => plan["segment_seconds"],
            "frame_rate" => plan["frame_rate"],
            "filters" => plan["filters"],
            "has_audio" => plan["has_audio"],
            "output_prefix" => "#{run.output_prefix}hls/#{rung["name"]}/",
            "source" => { "bytes" => bytes, "sha256" => result["sha256"] },
            "timeout_seconds" => timeout
          }
        )
      end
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
