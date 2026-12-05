# One delivery attempt. Retries are not job retries: the delivery's next_attempt_at says
# when it is due, and DeliverDueWebhooksJob picks it up.
class DeliverWebhookJob < ApplicationJob
  queue_as :webhooks

  RETRY_DELAYS = [ 1.minute, 5.minutes, 30.minutes, 2.hours, 6.hours, 24.hours ].freeze
  # Longer than an attempt can take. After it, a delivery whose job crashed is due again.
  CLAIM = 5.minutes

  def perform(delivery_id)
    return unless claim(delivery_id)

    delivery = WebhookDelivery.find(delivery_id)
    return delivery.update!(status: "failed", next_attempt_at: nil) unless delivery.webhook_endpoint.active

    result = Webhooks::Request.call(delivery.webhook_endpoint, delivery.payload.to_json)
    attempts = delivery.attempts + 1
    attributes = { attempts: attempts, last_response_code: result.code, last_response_body: result.body }
    if result.success?
      delivery.update!(attributes.merge(status: "delivered", delivered_at: Time.current, next_attempt_at: nil))
    elsif (delay = RETRY_DELAYS[attempts - 1])
      delivery.update!(attributes.merge(next_attempt_at: delay.from_now))
    else
      delivery.update!(attributes.merge(status: "failed", next_attempt_at: nil))
      Rails.logger.error({ event: "webhook.failed", delivery_id: delivery.id, type: delivery.event,
                           endpoint: delivery.webhook_endpoint.public_id, code: result.code }.to_json)
    end
  end

  private

  # True for one job only, however many were enqueued.
  def claim(id)
    WebhookDelivery.due.where(id: id).update_all(next_attempt_at: CLAIM.from_now) == 1
  end
end
