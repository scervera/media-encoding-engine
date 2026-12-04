class Tenant < ApplicationRecord
  public_id_prefix "ten"

  # Defaults applied when a request omits a feature. Overridable per tenant in config.
  DEFAULT_CONFIG = {
    "max_height" => 720,
    "first_rung" => 360,
    "superseded_run_retention_days" => 7,
    "remux_fast_path" => false,
    "max_source_bytes" => 20 * 1024**3,
    "max_duration_seconds" => 6 * 3600
  }.freeze

  has_many :api_keys, dependent: :destroy
  has_many :videos, dependent: :restrict_with_exception
  has_many :webhook_endpoints, dependent: :destroy
  has_many :signing_keys, dependent: :destroy

  validates :name, presence: true, uniqueness: true, format: { with: /\A[a-z0-9][a-z0-9_-]*\z/ }

  def effective_config
    DEFAULT_CONFIG.merge(config || {})
  end
end
