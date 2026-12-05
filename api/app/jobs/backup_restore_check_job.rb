# Weekly: restore the newest backup into a scratch database to prove it loads.
class BackupRestoreCheckJob < ApplicationJob
  queue_as :maintenance

  def perform
    Ops::Backup.new.verify! if Ops::Backup.configured?
  end
end
