# Every few minutes: log the engine's metrics and email about alerts that
# started, continue or stopped (Ops::Checks, Ops::Alerts).
class OpsCheckJob < ApplicationJob
  queue_as :maintenance

  def perform
    checks = Ops::Checks.new
    Rails.logger.info({ event: "ops.metrics", **checks.metrics }.to_json)
    Ops::Alerts.new.evaluate!(checks.failures)
  end
end
