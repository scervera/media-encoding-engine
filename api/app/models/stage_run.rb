class StageRun < ApplicationRecord
  STATUSES = %w[pending running succeeded failed skipped].freeze

  belongs_to :tenant
  belongs_to :run, class_name: "ProcessingRun", inverse_of: :stage_runs

  validates :stage, inclusion: { in: WorkItem::STAGES }
  validates :status, inclusion: { in: STATUSES }
end
