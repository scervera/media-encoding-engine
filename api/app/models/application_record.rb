class ApplicationRecord < ActiveRecord::Base
  primary_abstract_class

  # Assigns a prefixed random public id (for example "vid_...") on create.
  def self.public_id_prefix(prefix)
    before_validation(on: :create) { self.public_id ||= MediaEngine::PublicId.generate(prefix) }
    validates :public_id, presence: true, uniqueness: true
  end

  def to_param
    respond_to?(:public_id) ? public_id : super
  end
end
