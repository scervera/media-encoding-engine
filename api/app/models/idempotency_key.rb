class IdempotencyKey < ApplicationRecord
  TTL = 24.hours

  belongs_to :tenant

  scope :live, -> { where("created_at > ?", TTL.ago) }
end
