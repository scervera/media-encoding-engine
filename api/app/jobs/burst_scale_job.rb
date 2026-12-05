# Every minute: start or stop burst workers (Burst::Scaler). Off unless
# BURST_PROVISIONER and BURST_MAX are set.
class BurstScaleJob < ApplicationJob
  queue_as :maintenance

  def perform
    provisioner = Burst::Provisioner.build
    return unless provisioner && Burst::Scaler.setting("BURST_MAX").positive?

    Burst::Scaler.new(provisioner).run!
  end
end
