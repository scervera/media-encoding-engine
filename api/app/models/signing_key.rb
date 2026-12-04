# Public halves of Stream-compatible RS256 signing keys. Private keys are returned
# once (generated) or never seen (imported) and are never stored.
class SigningKey < ApplicationRecord
  SOURCES = %w[generated imported].freeze

  belongs_to :tenant

  validates :key_id, presence: true, uniqueness: true
  validates :public_jwk, presence: true
  validates :source, inclusion: { in: SOURCES }

  scope :active, -> { where(deleted_at: nil) }
end
