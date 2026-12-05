module Playback
  # Small files in the bucket that tell the edge Worker which run of a video to serve and
  # who may watch it, so it never needs the database.
  module Index
    CACHE_CONTROL = "public, max-age=30".freeze

    module_function

    # The run viewers see: the newest one with a playable rung.
    def run_for(video)
      video.processing_runs.where.not(first_playable_at: nil).order(:id).last
    end

    # Locks the video so that a change of visibility and a newly published run cannot
    # overwrite each other with old values.
    def write(video)
      video.with_lock do
        next unless (run = run_for(video))

        body = entry(video, run).to_json
        storage = MediaEngine::Storage.default
        [ "#{video.public_id}.json", "uid/#{video.compat_uid}.json" ].each do |name|
          storage.put("#{MediaEngine::Storage.prefix}index/#{name}", body, cache_control: CACHE_CONTROL)
        end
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
