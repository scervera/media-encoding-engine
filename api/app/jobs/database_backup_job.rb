# Nightly pg_dump to the bucket (Ops::Backup). A failure shows up as the
# "backup" alert at the next check.
class DatabaseBackupJob < ApplicationJob
  queue_as :maintenance

  def perform
    Ops::Backup.new.run! if Ops::Backup.configured?
  end
end
