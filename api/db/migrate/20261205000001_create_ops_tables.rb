class CreateOpsTables < ActiveRecord::Migration[8.1]
  def change
    # One row per alert the health checks have raised. Its state decides when
    # an email goes out: on firing, as a reminder while it lasts, and on recovery.
    create_table :ops_alerts do |t|
      t.string :key, null: false, index: { unique: true }
      t.string :status, null: false, default: "firing"
      t.text :summary, null: false
      t.datetime :fired_at, null: false
      t.datetime :notified_at
      t.datetime :resolved_at
      t.timestamps
    end

    create_table :database_backups do |t|
      t.string :status, null: false, default: "running"
      t.string :object_key
      t.bigint :bytes
      t.datetime :started_at, null: false
      t.datetime :finished_at
      t.text :error
      # The weekly restore test: the dump was restored into a scratch database.
      t.datetime :verified_at
      t.text :verify_error
      t.timestamps
      t.index [ :status, :finished_at ]
    end
  end
end
