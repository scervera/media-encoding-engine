# Append-only usage log.
class UsageEvent < ApplicationRecord
  belongs_to :tenant
  belongs_to :video, optional: true

  validates :kind, presence: true
  validates :quantity, numericality: true

  def readonly?
    persisted?
  end
end
