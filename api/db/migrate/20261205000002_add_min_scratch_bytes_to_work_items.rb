class AddMinScratchBytesToWorkItems < ActiveRecord::Migration[8.1]
  def change
    # Scratch disk a worker must have free to take the item. Burst workers have
    # small disks, so large sources are left to workers that can hold them.
    add_column :work_items, :min_scratch_bytes, :bigint, null: false, default: 0
  end
end
