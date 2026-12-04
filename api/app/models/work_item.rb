# One unit of work, claimed by a worker under a lease (build spec: "Worker agents
# and the work protocol"). Items start "blocked" until their dependencies finish.
class WorkItem < ApplicationRecord
  STAGES = %w[fetch probe encode publish assets audio transcribe frame finalize].freeze
  STATUSES = %w[blocked available leased completed failed canceled].freeze

  belongs_to :tenant
  belongs_to :run, class_name: "ProcessingRun", inverse_of: :work_items
  belongs_to :lease_owner, class_name: "Worker", optional: true

  validates :stage, inclusion: { in: STAGES }
  validates :status, inclusion: { in: STATUSES }

  scope :claimable, -> { where(status: "available").where("available_at IS NULL OR available_at <= ?", Time.current) }
end
