require "rails_helper"

RSpec.describe "Reprocessing and deleting a video" do
  let!(:storage) { stub_storage }
  let(:worker) { Worker.issue!(name: "w-#{SecureRandom.hex(2)}", kind: "linux").first }
  let(:tenant) { create(:tenant) }
  let!(:video) { start_video(tenant: tenant, external_ref: "sermon_1") }
  let(:events) { WebhookDelivery.order(:id).pluck(:event) }

  before { create(:webhook_endpoint, tenant: tenant, events: WebhookEndpoint::EVENTS) }

  def finish(run, max_height: 360)
    run.update!(features: run.features.merge("thumbnails" => false, "ladder" => { "max_height" => max_height, "first_rung" => 360 }))
    item = claim!(worker)
    Pipeline::Coordinator.complete!(item, item.lease_token, fetch_result)
    complete_next
  end

  def complete_next
    item = claim!(worker)
    Pipeline::Coordinator.complete!(item, item.lease_token, encode_result(item.rung))
    perform_enqueued_jobs(only: [ PublishRunJob, FinalizeRunJob ])
  end

  it "keeps viewers on the old run until the new one is complete, then removes the old files" do
    first = video.current_run
    finish(first)
    expect(video.reload.status).to eq("ready")
    expect(events).to eq(%w[video.playable video.ready])

    Videos::Reprocess.call(video, {})
    second = video.reload.current_run
    expect(second).to have_attributes(kind: "reprocess", status: "running")
    finish(second, max_height: 480)
    expect(video.reload.status).to eq("playable")
    expect(Playback::Index.run_for(video)).to eq(first)
    complete_next
    expect(video.reload.status).to eq("ready")
    expect(Playback::Index.run_for(video)).to eq(second)

    travel 6.days
    CleanupJob.perform_now
    expect(storage).not_to have_received(:delete_prefix)
    travel 2.days
    2.times { CleanupJob.perform_now }
    expect(storage).to have_received(:delete_prefix).with(first.output_prefix).once
    expect(storage).not_to have_received(:delete_prefix).with(second.output_prefix)
  end

  it "does not reprocess a video that is still being processed" do
    expect { Videos::Reprocess.call(video, {}) }.to raise_error(ErrorRendering::ApiError, /ready or failed/)
  end

  it "stops the work, removes the files and frees the reference" do
    item = claim!(worker)
    Videos::Delete.call(video)
    expect(video.reload).to have_attributes(status: "deleting", external_ref: nil, source_url: nil)
    expect { Pipeline::Coordinator.heartbeat!(item.reload, item.lease_token) }.to raise_error(Pipeline::Coordinator::LeaseLost)

    # A worker may still be uploading, so the files are removed again a little later.
    perform_enqueued_jobs(only: DeleteVideoJob, at: 1.minute.from_now)
    expect(video.reload.status).to eq("deleting")
    perform_enqueued_jobs(only: DeleteVideoJob, at: 3.minutes.from_now)
    expect(video.reload.status).to eq("deleted")
    expect(storage).to have_received(:delete_prefix).with("video-engine/#{tenant.public_id}/#{video.public_id}/").twice
    expect(storage).to have_received(:delete).with("video-engine/index/uid/#{video.compat_uid}.json").twice
    expect(events).to eq(%w[video.deleted])
    expect(WebhookDelivery.last.payload["data"]).to include("external_ref" => "sermon_1", "status" => "deleted")

    stub_public_dns
    again = Videos::Create.call(tenant: tenant, params: { source_url: "https://b.example/a.mp4", external_ref: "sermon_1" })
    expect(again.created).to be(true)

    UsageEvent.create!(tenant: tenant, video: video, kind: "encoded_media_seconds", quantity: 8, occurred_at: Time.current)
    travel 31.days
    CleanupJob.perform_now
    expect(Video.exists?(video.id)).to be(false)
    expect(UsageEvent.count).to eq(1)
  end

  it "reports a failure" do
    item = claim!(worker)
    Pipeline::Coordinator.fail!(item, item.lease_token, error_code: "invalid_media", retryable: false)
    expect(events).to eq(%w[video.failed])
    expect(WebhookDelivery.last.payload["data"]).to include("error_code" => "invalid_media", "status" => "failed")
  end
end
