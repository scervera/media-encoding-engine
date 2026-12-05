module Webhooks
  # Queues an event for every endpoint that subscribes to it. M6 delivers them.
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
      run.tenant.webhook_endpoints.where(active: true, kind: "native").where("? = ANY(events)", type).find_each do |endpoint|
        endpoint.webhook_deliveries.create!(tenant: run.tenant, event_id: event[:id], event: type, payload: event)
      end
    end
  end
end
