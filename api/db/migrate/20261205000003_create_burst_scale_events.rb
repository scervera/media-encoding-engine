class CreateBurstScaleEvents < ActiveRecord::Migration[8.1]
  def change
    # Each decision the burst scaler acted on, for the cooldown and for the record.
    create_table :burst_scale_events do |t|
      t.string :provisioner, null: false
      t.integer :from_count, null: false
      t.integer :to_count, null: false
      t.text :reason, null: false
      t.text :error
      t.datetime :created_at, null: false
      t.index :created_at
    end
  end
end
