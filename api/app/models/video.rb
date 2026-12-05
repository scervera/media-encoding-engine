class Video < ApplicationRecord
  # Status machine from the build spec. Transcription has its own status on the
  # run and never moves a playable or ready video to failed.
  TRANSITIONS = {
    "created" => %w[processing deleting],
    "processing" => %w[playable ready failed deleting],
    "playable" => %w[ready failed deleting],
    "ready" => %w[processing deleting],
    "failed" => %w[processing deleting],
    "deleting" => %w[deleted],
    "deleted" => []
  }.freeze
  STATUSES = TRANSITIONS.keys.freeze
  VISIBILITIES = %w[public signed].freeze
  KINDS = %w[video audio].freeze

  class InvalidTransition < StandardError; end

  public_id_prefix "vid"
  encrypts :source_url

  belongs_to :tenant
  belongs_to :current_run, class_name: "ProcessingRun", optional: true
  has_many :processing_runs, dependent: :destroy
  has_many :renditions, dependent: :destroy
  has_many :artifacts, dependent: :destroy

  before_validation(on: :create) { self.compat_uid ||= SecureRandom.hex(16) }

  validates :compat_uid, presence: true, uniqueness: true, format: { with: /\A[0-9a-f]{32}\z/ }
  validates :status, inclusion: { in: STATUSES }
  validates :visibility, inclusion: { in: VISIBILITIES }
  validates :kind, inclusion: { in: KINDS }

  scope :not_deleted, -> { where.not(status: "deleted") }

  def can_transition_to?(new_status)
    TRANSITIONS.fetch(status).include?(new_status.to_s)
  end

  # Every run's files are below this: {prefix}{tenant_id}/{video_id}/
  def output_prefix
    "#{MediaEngine::Storage.prefix}#{tenant.public_id}/#{public_id}/"
  end

  # Moves to new_status, setting the matching timestamp. Raises on an illegal transition.
  def transition_to!(new_status, **attributes)
    new_status = new_status.to_s
    raise InvalidTransition, "#{status} -> #{new_status}" unless can_transition_to?(new_status)

    now = Time.current
    stamps = case new_status
    when "playable" then { playable_at: now }
    when "ready" then { ready_at: now, playable_at: playable_at || now }
    when "deleted" then { deleted_at: now }
    else {}
    end
    update!(attributes.merge(stamps).merge(status: new_status))
  end
end
