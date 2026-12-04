class Artifact < ApplicationRecord
  KINDS = %w[poster sprite sprite_vtt audio transcript_json transcript_vtt frame].freeze

  belongs_to :tenant
  belongs_to :video
  belongs_to :run, class_name: "ProcessingRun", inverse_of: :artifacts

  validates :kind, inclusion: { in: KINDS }
  validates :path, presence: true
end
