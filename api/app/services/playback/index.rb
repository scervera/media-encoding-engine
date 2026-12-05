module Playback
  # Small files in the bucket that tell the edge Worker which run of a video to serve and
  # who may watch it, so it never needs the database.
  module Index
    CACHE_CONTROL = "public, max-age=30".freeze

    module_function

    # The run viewers see: the newest complete one. Before there is one, the newest with
    # a playable rung. A run that is replacing another does not take over half finished.
    def run_for(video)
      runs = video.processing_runs.where(purged_at: nil).order(:id)
      runs.where.not(ready_at: nil).last || runs.where.not(first_playable_at: nil).last
    end

    def names(video)
      [ "#{video.public_id}.json", "uid/#{video.compat_uid}.json" ].map { |name| "#{MediaEngine::Storage.prefix}index/#{name}" }
    end

    def delete(video)
      names(video).each { |key| MediaEngine::Storage.default.delete(key) }
    end

    # Locks the video so that a change of visibility and a newly published run cannot
    # overwrite each other with old values.
    def write(video)
      video.with_lock do
        next unless (run = run_for(video))

        body = entry(video, run).to_json
        names(video).each { |key| MediaEngine::Storage.default.put(key, body, cache_control: CACHE_CONTROL) }
      end
    end

    def entry(video, run)
      {
        video_id: video.public_id, tenant_id: video.tenant.public_id, run_id: run.public_id,
        visibility: video.visibility, height: video.height.to_i, duration: video.duration_seconds.to_f,
        segment_seconds: segment_seconds(video, run)
      }
    end

    # The average, so that a full viewing adds up to the video's length.
    def segment_seconds(video, run)
      item = run.work_items.where(stage: "encode", status: "completed").first
      count = item&.result&.dig("rendition", "segment_count").to_i
      count.positive? ? (video.duration_seconds.to_f / count).round(3) : 6.0
    end
  end
end
