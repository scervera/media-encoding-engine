module Playback
  # Frames on demand (D4). The edge Worker has already rounded the request to a whole
  # second and a fixed height, so a video has a limited number of them.
  module Frames
    HEIGHTS = [ 180, 360, 720, 1080 ].freeze
    MAX_PER_RUN = 200
    WAIT = 10.seconds
    POLL_INTERVAL = 0.2

    module_function

    # Returns :ready, :failed, :limit or :timeout.
    def call(run, time:, height:)
      item = find(run, time, height) || create(run, time, height)
      return :limit unless item

      deadline = WAIT.from_now
      loop do
        return :ready if item.status == "completed"
        return :failed if item.status.in?(%w[failed canceled])
        return :timeout if Time.current > deadline

        sleep POLL_INTERVAL
        item.reload
      end
    end

    def valid?(run, time, height)
      video = run.video
      video.kind == "video" && !video.status.in?(%w[deleting deleted]) && run.purged_at.nil? && time.between?(0, video.duration_seconds.to_f) &&
        (height == video.height || (HEIGHTS.include?(height) && height < video.height))
    end

    def find(run, time, height)
      run.work_items.find_by(stage: "frame", rung: frame_name(time, height))
    end

    def create(run, time, height)
      return if run.work_items.where(stage: "frame").count >= MAX_PER_RUN

      # The smallest rung that is large enough, or the largest there is.
      rungs = run.renditions.published.order(:height).to_a
      rung = rungs.find { |rendition| rendition.height.to_i >= height } || rungs.last
      Pipeline::Coordinator.create_item!(run, "frame", rung: frame_name(time, height), payload: {
        "time" => time, "height" => height, "output_prefix" => run.output_prefix,
        "playlist_path" => rung.playlist_path, "path" => "frames/#{frame_name(time, height)}.jpg", "timeout_seconds" => 60
      })
    rescue ActiveRecord::RecordNotUnique
      find(run, time, height) # another viewer asked at the same moment
    end

    def frame_name(time, height)
      "t#{time}_h#{height}"
    end
  end
end
