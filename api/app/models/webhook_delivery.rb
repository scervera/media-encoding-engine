class WebhookDelivery < ApplicationRecord
  STATUSES = %w[pending delivered failed].freeze

  belongs_to :tenant
  belongs_to :webhook_endpoint

  scope :due, -> { where(status: "pending", next_attempt_at: ..Time.current) }

  validates :event_id, :event, presence: true
  validates :status, inclusion: { in: STATUSES }
end
