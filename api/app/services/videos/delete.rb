module Videos
  # DELETE /v1/videos/:id: stops all work at once; DeleteVideoJob removes the files.
  module Delete
    module_function

    def call(video)
      MediaEngine::Deadlock.retrying { Video.transaction { stop(video) } }
    end

    def stop(video)
      # Locked in the order the pipeline uses: items, runs, video.
      items = WorkItem.where(run: video.processing_runs)
      working = items.order(:id).lock.to_a.any? { |item| item.status == "leased" }
      runs = video.processing_runs.order(:id).lock.to_a
      video.lock!
      return if video.status.in?(%w[deleting deleted])

      runs.each { |run| run.update!(status: "canceled", finished_at: Time.current) if run.status.in?(%w[pending running]) }
      items.where(status: %w[blocked available leased]).update_all(status: "canceled", updated_at: Time.current)
      # Frees the reference for a new video, and forgets the presigned URL.
      external_ref = video.external_ref
      video.transition_to!(:deleting, external_ref: nil, source_url: nil)
      DeleteVideoJob.perform_later(video.id, external_ref, working)
    end
  end
end
