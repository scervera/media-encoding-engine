class ApiKey < ApplicationRecord
  TOKEN_KIND = "mek".freeze
  SCOPES = %w[native compat].freeze

  belongs_to :tenant

  validates :label, :prefix, :key_digest, presence: true
  validate :scopes_are_known

  scope :active, -> { where(revoked_at: nil) }

  # Creates a key and returns [api_key, token]. The token is shown once and never stored.
  def self.issue!(tenant:, label:, scopes:)
    prefix, token, digest = MediaEngine::SecretToken.generate(TOKEN_KIND)
    key = create!(tenant: tenant, label: label, scopes: Array(scopes).map(&:to_s), prefix: prefix, key_digest: digest)
    [ key, token ]
  end

  # Returns the active key for a bearer token, or nil.
  def self.authenticate(token)
    parsed = MediaEngine::SecretToken.parse(token)
    return nil unless parsed && parsed.kind == TOKEN_KIND

    key = active.find_by(prefix: parsed.prefix)
    key if key && MediaEngine::SecretToken.matches?(token, key.key_digest)
  end

  def scope?(scope)
    scopes.include?(scope.to_s)
  end

  def revoke!
    update!(revoked_at: Time.current)
  end

  private

  def scopes_are_known
    errors.add(:scopes, "must include at least one scope") if scopes.blank?
    unknown = scopes - SCOPES
    errors.add(:scopes, "unknown: #{unknown.join(", ")}") if unknown.any?
  end
end
