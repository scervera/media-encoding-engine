class WebhookEndpoint < ApplicationRecord
  KINDS = %w[native stream_compat].freeze
  EVENTS = %w[
    video.playable video.ready video.failed
    video.transcript.ready video.transcript.failed video.deleted
  ].freeze

  public_id_prefix "whk"
  encrypts :secret, :previous_secret

  belongs_to :tenant
  has_many :webhook_deliveries, dependent: :destroy

  before_validation(on: :create) { self.secret ||= self.class.generate_secret }

  validates :kind, inclusion: { in: KINDS }
  validates :url, presence: true
  validate :url_is_safe
  validate :events_are_known

  def self.generate_secret
    "whsec_#{SecureRandom.alphanumeric(40)}"
  end

  # Secrets that currently sign deliveries: the new one, plus the previous one during rotation.
  def signing_secrets
    secrets = [ secret ]
    secrets << previous_secret if previous_secret.present? && previous_secret_expires_at&.future?
    secrets
  end

  def rotate_secret!(overlap: 24.hours)
    update!(previous_secret: secret, previous_secret_expires_at: overlap.from_now, secret: self.class.generate_secret)
  end

  private

  # Shape check only. The SSRF check (resolved address, no private ranges) runs at
  # delivery time, because DNS can change after the endpoint is saved.
  def url_is_safe
    uri = URI.parse(url.to_s)
    scheme = uri.is_a?(URI::HTTPS) || (uri.is_a?(URI::HTTP) && MediaEngine::SourceUrl.insecure_allowed?)
    errors.add(:url, "must be an https URL with a host") unless scheme && uri.host.present? && uri.userinfo.nil?
  rescue URI::InvalidURIError
    errors.add(:url, "is not a valid URL")
  end

  def events_are_known
    unknown = events - EVENTS
    errors.add(:events, "unknown: #{unknown.join(", ")}") if unknown.any?
  end
end
