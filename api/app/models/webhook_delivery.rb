class WebhookDelivery < ApplicationRecord
  STATUSES = %w[pending delivered failed].freeze

  belongs_to :tenant
  belongs_to :webhook_endpoint

  validates :event_id, :event, presence: true
  validates :status, inclusion: { in: STATUSES }
end
