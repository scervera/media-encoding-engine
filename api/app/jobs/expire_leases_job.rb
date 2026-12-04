# Recurring: work items whose worker stopped heartbeating become available again
# (or fail once their retries are spent).
class ExpireLeasesJob < ApplicationJob
  queue_as :maintenance

  def perform
    Pipeline::Coordinator.expire_leases!
  end
end
