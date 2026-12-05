class AddReadyAndPurgedAtToRuns < ActiveRecord::Migration[8.1]
  # ready_at: every rung is published. purged_at: the run's files are deleted.
  def change
    change_table :processing_runs, bulk: true do |t|
      t.datetime :ready_at
      t.datetime :purged_at
    end
  end
end
