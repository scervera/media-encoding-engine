class OpsAlert < ApplicationRecord
  STATUSES = %w[firing resolved].freeze

  scope :firing, -> { where(status: "firing") }

  validates :key, :summary, :fired_at, presence: true
  validates :status, inclusion: { in: STATUSES }
end
