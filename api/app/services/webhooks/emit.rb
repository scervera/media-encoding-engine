module Webhooks
  # Queues an event for every endpoint that subscribes to it. A Stream-compatible endpoint
  # gets Cloudflare's payload, and only the two events Stream has.
  module Emit
    module_function

    def call(type, run, data = {})
      video = run.video
      event = {
        id: "evt_#{SecureRandom.alphanumeric(16).downcase}", type: type, created_at: Time.current.utc.iso8601,
        tenant_id: run.tenant.public_id,
        data: { video_id: video.public_id, external_ref: video.external_ref, run_id: run.public_id,
                status: video.status }.merge(data)
      }
      run.tenant.webhook_endpoints.where(active: true).where("? = ANY(events)", type).find_each do |endpoint|
        payload = endpoint.kind == "stream_compat" ? StreamCompat::VideoObject.new(video).as_json : event
        delivery = endpoint.webhook_deliveries.create!(
          tenant: run.tenant, event_id: event[:id], event: type, payload: payload, next_attempt_at: Time.current
        )
        DeliverWebhookJob.perform_later(delivery.id)
      end
    end
  end
end
