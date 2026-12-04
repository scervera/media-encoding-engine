class CreateEngineTables < ActiveRecord::Migration[8.1]
  # The engine's data model (build spec: "Data model and state machine").
  # Every table that belongs to a customer carries tenant_id, even though v1
  # runs one tenant per engine. Public ids are prefixed random strings.
  def change
    create_table :tenants do |t|
      t.string :public_id, null: false
      t.string :name, null: false
      t.jsonb :config, null: false, default: {}
      t.string :compat_account_id
      t.timestamps
      t.index :public_id, unique: true
      t.index :name, unique: true
      t.index :compat_account_id, unique: true
    end

    create_table :api_keys do |t|
      t.references :tenant, null: false, foreign_key: true
      t.string :prefix, null: false
      t.string :key_digest, null: false
      t.string :label, null: false
      t.string :scopes, array: true, null: false, default: []
      t.datetime :last_used_at
      t.datetime :revoked_at
      t.timestamps
      t.index :prefix, unique: true
    end

    create_table :videos do |t|
      t.references :tenant, null: false, foreign_key: true
      t.string :public_id, null: false
      t.string :compat_uid, null: false
      t.string :external_ref
      t.string :status, null: false, default: "created"
      t.string :visibility, null: false, default: "public"
      t.string :kind, null: false, default: "video"
      t.text :source_url # encrypted: presigned URLs carry secrets
      t.boolean :has_audio
      t.decimal :duration_seconds, precision: 12, scale: 3
      t.integer :width
      t.integer :height
      t.jsonb :metadata, null: false, default: {}
      t.bigint :current_run_id
      t.string :error_code
      t.datetime :playable_at
      t.datetime :ready_at
      t.datetime :deleted_at
      t.timestamps
      t.index :public_id, unique: true
      t.index :compat_uid, unique: true
      t.index [ :tenant_id, :external_ref ], unique: true, where: "external_ref IS NOT NULL",
        name: "index_videos_on_tenant_and_external_ref"
      t.index [ :tenant_id, :status, :id ]
    end

    create_table :processing_runs do |t|
      t.references :tenant, null: false, foreign_key: true
      t.references :video, null: false, foreign_key: true
      t.string :public_id, null: false
      t.string :kind, null: false, default: "initial"
      t.string :status, null: false, default: "pending"
      t.string :transcript_status, null: false, default: "not_requested"
      t.jsonb :features, null: false, default: {}
      t.integer :attempt, null: false, default: 1
      t.datetime :started_at
      t.datetime :first_playable_at
      t.datetime :finished_at
      t.string :error_code
      t.timestamps
      t.index :public_id, unique: true
    end
    add_foreign_key :videos, :processing_runs, column: :current_run_id

    create_table :workers do |t|
      t.string :public_id, null: false
      t.string :name, null: false
      t.string :kind, null: false
      t.jsonb :capabilities, null: false, default: {}
      t.string :token_prefix, null: false
      t.string :token_digest, null: false
      t.datetime :last_seen_at
      t.datetime :disabled_at
      t.timestamps
      t.index :public_id, unique: true
      t.index :name, unique: true
      t.index :token_prefix, unique: true
    end

    create_table :work_items do |t|
      t.references :tenant, null: false, foreign_key: true
      t.references :run, null: false, foreign_key: { to_table: :processing_runs }
      t.string :stage, null: false
      t.string :rung, null: false, default: ""
      t.string :status, null: false, default: "blocked"
      t.integer :priority, null: false, default: 100
      t.jsonb :requires, null: false, default: []
      t.jsonb :depends_on, null: false, default: []
      t.jsonb :payload, null: false, default: {}
      t.jsonb :result, null: false, default: {}
      t.integer :attempts, null: false, default: 0
      t.integer :max_attempts, null: false, default: 1
      t.datetime :available_at
      t.references :lease_owner, foreign_key: { to_table: :workers }
      t.string :lease_token
      t.datetime :lease_expires_at
      t.string :last_error_code
      t.text :last_error
      t.timestamps
      t.index [ :status, :available_at ]
      t.index [ :run_id, :stage, :rung ], unique: true
      t.index :lease_expires_at, where: "status = 'leased'"
    end

    create_table :stage_runs do |t|
      t.references :tenant, null: false, foreign_key: true
      t.references :run, null: false, foreign_key: { to_table: :processing_runs }
      t.string :stage, null: false
      t.string :rung, null: false, default: ""
      t.string :status, null: false, default: "pending"
      t.integer :attempts, null: false, default: 0
      t.decimal :progress, precision: 5, scale: 2, null: false, default: 0
      t.datetime :started_at
      t.datetime :finished_at
      t.text :error
      t.jsonb :metrics, null: false, default: {}
      t.timestamps
      t.index [ :run_id, :stage, :rung ], unique: true
    end

    create_table :renditions do |t|
      t.references :tenant, null: false, foreign_key: true
      t.references :video, null: false, foreign_key: true
      t.references :run, null: false, foreign_key: { to_table: :processing_runs }
      t.string :name, null: false
      t.integer :width
      t.integer :height
      t.integer :video_bitrate
      t.integer :average_bandwidth
      t.integer :peak_bandwidth
      t.decimal :frame_rate, precision: 6, scale: 3
      t.string :codecs
      t.string :codec
      t.string :playlist_path
      t.bigint :bytes
      t.datetime :published_at
      t.timestamps
      t.index [ :run_id, :name ], unique: true
    end

    create_table :artifacts do |t|
      t.references :tenant, null: false, foreign_key: true
      t.references :video, null: false, foreign_key: true
      t.references :run, null: false, foreign_key: { to_table: :processing_runs }
      t.string :kind, null: false
      t.string :path, null: false
      t.bigint :bytes
      t.string :content_type
      t.jsonb :metadata, null: false, default: {}
      t.timestamps
      t.index [ :run_id, :path ], unique: true
      t.index [ :video_id, :kind ]
    end

    create_table :signing_keys do |t|
      t.references :tenant, null: false, foreign_key: true
      t.string :key_id, null: false
      t.jsonb :public_jwk, null: false
      t.string :source, null: false, default: "generated"
      t.datetime :deleted_at
      t.timestamps
      t.index :key_id, unique: true
    end

    create_table :webhook_endpoints do |t|
      t.references :tenant, null: false, foreign_key: true
      t.string :public_id, null: false
      t.string :kind, null: false, default: "native"
      t.string :url, null: false
      t.text :secret, null: false          # encrypted
      t.text :previous_secret              # encrypted; signs alongside during rotation
      t.datetime :previous_secret_expires_at
      t.string :events, array: true, null: false, default: []
      t.boolean :active, null: false, default: true
      t.timestamps
      t.index :public_id, unique: true
    end

    create_table :webhook_deliveries do |t|
      t.references :tenant, null: false, foreign_key: true
      t.references :webhook_endpoint, null: false, foreign_key: true
      t.string :event_id, null: false
      t.string :event, null: false
      t.jsonb :payload, null: false
      t.string :status, null: false, default: "pending"
      t.integer :attempts, null: false, default: 0
      t.datetime :next_attempt_at
      t.integer :last_response_code
      t.text :last_response_body
      t.datetime :delivered_at
      t.timestamps
      t.index [ :webhook_endpoint_id, :event_id ], unique: true
      t.index [ :status, :next_attempt_at ]
    end

    create_table :usage_events do |t|
      t.references :tenant, null: false, foreign_key: true
      t.references :video, foreign_key: true
      t.string :kind, null: false
      t.decimal :quantity, precision: 18, scale: 3, null: false
      t.datetime :occurred_at, null: false
      t.jsonb :metadata, null: false, default: {}
      t.datetime :created_at, null: false
      t.index [ :tenant_id, :kind, :occurred_at ]
    end

    # Idempotency-Key handling for POST requests (honored for 24 hours).
    create_table :idempotency_keys do |t|
      t.references :tenant, null: false, foreign_key: true
      t.string :key, null: false
      t.string :request_fingerprint, null: false
      t.integer :response_status
      t.jsonb :response_body
      t.timestamps
      t.index [ :tenant_id, :key ], unique: true
      t.index :created_at
    end
  end
end
