class BurstScaleEvent < ApplicationRecord
  validates :provisioner, :reason, presence: true
end
