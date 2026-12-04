class AddAcknowledgedAtToWorkItems < ActiveRecord::Migration[8.1]
  # A claimed item is acknowledged by the worker's first heartbeat. An
  # unacknowledged lease is short and goes back to the queue without using an
  # attempt (the claim response never reached a live worker).
  def change
    add_column :work_items, :acknowledged_at, :datetime
  end
end
