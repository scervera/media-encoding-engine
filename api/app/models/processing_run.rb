class ProcessingRun < ApplicationRecord
  KINDS = %w[initial reprocess].freeze
  STATUSES = %w[pending running succeeded failed canceled].freeze
  TRANSCRIPT_STATUSES = %w[not_requested pending running succeeded failed].freeze

  public_id_prefix "run"

  belongs_to :tenant
  belongs_to :video
  has_many :work_items, foreign_key: :run_id, dependent: :destroy, inverse_of: :run
  has_many :stage_runs, foreign_key: :run_id, dependent: :destroy, inverse_of: :run
  has_many :renditions, foreign_key: :run_id, dependent: :destroy, inverse_of: :run
  has_many :artifacts, foreign_key: :run_id, dependent: :destroy, inverse_of: :run

  validates :kind, inclusion: { in: KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :transcript_status, inclusion: { in: TRANSCRIPT_STATUSES }

  # Output prefix for this run: {prefix}{tenant_id}/{video_id}/{run_id}/
  def output_prefix(base_prefix = MediaEngine::Storage.prefix)
    "#{base_prefix}#{tenant.public_id}/#{video.public_id}/#{public_id}/"
  end
end
