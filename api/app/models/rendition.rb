class Rendition < ApplicationRecord
  belongs_to :tenant
  belongs_to :video
  belongs_to :run, class_name: "ProcessingRun", inverse_of: :renditions

  validates :name, presence: true

  scope :published, -> { where.not(published_at: nil) }
end
