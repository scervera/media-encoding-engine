class AddMediaInfoAndPlan < ActiveRecord::Migration[8.1]
  def change
    # Normalized probe result (codec, frame rate, rotation, HDR, audio...)
    add_column :videos, :media_info, :jsonb, null: false, default: {}

    # The encode plan built from the probe, and what the fetch stage found.
    add_column :processing_runs, :plan, :jsonb, null: false, default: {}
    add_column :processing_runs, :source_bytes, :bigint
    add_column :processing_runs, :source_sha256, :string
  end
end
