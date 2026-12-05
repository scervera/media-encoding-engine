class DatabaseBackup < ApplicationRecord
  STATUSES = %w[running succeeded failed].freeze

  scope :succeeded, -> { where(status: "succeeded") }

  validates :status, inclusion: { in: STATUSES }
  validates :started_at, presence: true
end
