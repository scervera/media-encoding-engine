# Recurring: retries, and deliveries whose job was lost.
class DeliverDueWebhooksJob < ApplicationJob
  queue_as :maintenance

  def perform
    WebhookDelivery.due.order(:id).limit(500).ids.each { |id| DeliverWebhookJob.perform_later(id) }
  end
end
