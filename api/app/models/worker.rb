# A worker agent (Mac Studio under launchd, or a Linux container). Workers reach
# only the /internal/v1 worker protocol, with their own token.
class Worker < ApplicationRecord
  TOKEN_KIND = "mew".freeze
  # burst: started and stopped by Burst::Provisioner, so it is not missed when silent.
  KINDS = %w[mac linux burst].freeze

  public_id_prefix "wkr"

  validates :name, presence: true, uniqueness: true
  validates :kind, inclusion: { in: KINDS }

  scope :enabled, -> { where(disabled_at: nil) }

  def self.issue!(name:, kind:)
    prefix, token, digest = MediaEngine::SecretToken.generate(TOKEN_KIND)
    worker = create!(name: name, kind: kind, token_prefix: prefix, token_digest: digest)
    [ worker, token ]
  end

  def self.authenticate(token)
    parsed = MediaEngine::SecretToken.parse(token)
    return nil unless parsed && parsed.kind == TOKEN_KIND

    worker = enabled.find_by(token_prefix: parsed.prefix)
    worker if worker && MediaEngine::SecretToken.matches?(token, worker.token_digest)
  end
end
