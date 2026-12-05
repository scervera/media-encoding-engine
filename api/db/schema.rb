# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_05_000003) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "api_keys", force: :cascade do |t|
    t.bigint "tenant_id", null: false
    t.string "prefix", null: false
    t.string "key_digest", null: false
    t.string "label", null: false
    t.string "scopes", default: [], null: false, array: true
    t.datetime "last_used_at"
    t.datetime "revoked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["prefix"], name: "index_api_keys_on_prefix", unique: true
    t.index ["tenant_id"], name: "index_api_keys_on_tenant_id"
  end

  create_table "artifacts", force: :cascade do |t|
    t.bigint "tenant_id", null: false
    t.bigint "video_id", null: false
    t.bigint "run_id", null: false
    t.string "kind", null: false
    t.string "path", null: false
    t.bigint "bytes"
    t.string "content_type"
    t.jsonb "metadata", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["run_id", "path"], name: "index_artifacts_on_run_id_and_path", unique: true
    t.index ["run_id"], name: "index_artifacts_on_run_id"
    t.index ["tenant_id"], name: "index_artifacts_on_tenant_id"
    t.index ["video_id", "kind"], name: "index_artifacts_on_video_id_and_kind"
    t.index ["video_id"], name: "index_artifacts_on_video_id"
  end

  create_table "burst_scale_events", force: :cascade do |t|
    t.string "provisioner", null: false
    t.integer "from_count", null: false
    t.integer "to_count", null: false
    t.text "reason", null: false
    t.text "error"
    t.datetime "created_at", null: false
    t.index ["created_at"], name: "index_burst_scale_events_on_created_at"
  end

  create_table "database_backups", force: :cascade do |t|
    t.string "status", default: "running", null: false
    t.string "object_key"
    t.bigint "bytes"
    t.datetime "started_at", null: false
    t.datetime "finished_at"
    t.text "error"
    t.datetime "verified_at"
    t.text "verify_error"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["status", "finished_at"], name: "index_database_backups_on_status_and_finished_at"
  end

  create_table "idempotency_keys", force: :cascade do |t|
    t.bigint "tenant_id", null: false
    t.string "key", null: false
    t.string "request_fingerprint", null: false
    t.integer "response_status"
    t.jsonb "response_body"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_at"], name: "index_idempotency_keys_on_created_at"
    t.index ["tenant_id", "key"], name: "index_idempotency_keys_on_tenant_id_and_key", unique: true
    t.index ["tenant_id"], name: "index_idempotency_keys_on_tenant_id"
  end

  create_table "ops_alerts", force: :cascade do |t|
    t.string "key", null: false
    t.string "status", default: "firing", null: false
    t.text "summary", null: false
    t.datetime "fired_at", null: false
    t.datetime "notified_at"
    t.datetime "resolved_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key"], name: "index_ops_alerts_on_key", unique: true
  end

  create_table "processing_runs", force: :cascade do |t|
    t.bigint "tenant_id", null: false
    t.bigint "video_id", null: false
    t.string "public_id", null: false
    t.string "kind", default: "initial", null: false
    t.string "status", default: "pending", null: false
    t.string "transcript_status", default: "not_requested", null: false
    t.jsonb "features", default: {}, null: false
    t.integer "attempt", default: 1, null: false
    t.datetime "started_at"
    t.datetime "first_playable_at"
    t.datetime "finished_at"
    t.string "error_code"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "plan", default: {}, null: false
    t.bigint "source_bytes"
    t.string "source_sha256"
    t.datetime "ready_at"
    t.datetime "purged_at"
    t.index ["public_id"], name: "index_processing_runs_on_public_id", unique: true
    t.index ["tenant_id"], name: "index_processing_runs_on_tenant_id"
    t.index ["video_id"], name: "index_processing_runs_on_video_id"
  end

  create_table "renditions", force: :cascade do |t|
    t.bigint "tenant_id", null: false
    t.bigint "video_id", null: false
    t.bigint "run_id", null: false
    t.string "name", null: false
    t.integer "width"
    t.integer "height"
    t.integer "video_bitrate"
    t.integer "average_bandwidth"
    t.integer "peak_bandwidth"
    t.decimal "frame_rate", precision: 6, scale: 3
    t.string "codecs"
    t.string "codec"
    t.string "playlist_path"
    t.bigint "bytes"
    t.datetime "published_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["run_id", "name"], name: "index_renditions_on_run_id_and_name", unique: true
    t.index ["run_id"], name: "index_renditions_on_run_id"
    t.index ["tenant_id"], name: "index_renditions_on_tenant_id"
    t.index ["video_id"], name: "index_renditions_on_video_id"
  end

  create_table "signing_keys", force: :cascade do |t|
    t.bigint "tenant_id", null: false
    t.string "key_id", null: false
    t.jsonb "public_jwk", null: false
    t.string "source", default: "generated", null: false
    t.datetime "deleted_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key_id"], name: "index_signing_keys_on_key_id", unique: true
    t.index ["tenant_id"], name: "index_signing_keys_on_tenant_id"
  end

  create_table "solid_queue_batch_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.bigint "batch_id", null: false
    t.datetime "created_at", null: false
    t.index ["batch_id"], name: "index_solid_queue_batch_executions_on_batch_id"
    t.index ["job_id"], name: "index_solid_queue_batch_executions_on_job_id", unique: true
  end

  create_table "solid_queue_batches", force: :cascade do |t|
    t.string "active_job_batch_id"
    t.string "description"
    t.text "on_finish"
    t.text "on_success"
    t.text "on_failure"
    t.text "metadata"
    t.integer "total_jobs", default: 0, null: false
    t.integer "completed_jobs", default: 0, null: false
    t.integer "failed_jobs", default: 0, null: false
    t.datetime "enqueued_at"
    t.datetime "finished_at"
    t.datetime "failed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["active_job_batch_id"], name: "index_solid_queue_batches_on_active_job_batch_id", unique: true
    t.index ["finished_at"], name: "index_solid_queue_batches_on_finished_at"
  end

  create_table "solid_queue_blocked_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.string "queue_name", null: false
    t.integer "priority", default: 0, null: false
    t.string "concurrency_key", null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.index ["concurrency_key", "priority", "job_id"], name: "index_solid_queue_blocked_executions_for_release"
    t.index ["expires_at", "concurrency_key"], name: "index_solid_queue_blocked_executions_for_maintenance"
    t.index ["job_id"], name: "index_solid_queue_blocked_executions_on_job_id", unique: true
  end

  create_table "solid_queue_claimed_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.bigint "process_id"
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_claimed_executions_on_job_id", unique: true
    t.index ["process_id", "job_id"], name: "index_solid_queue_claimed_executions_on_process_id_and_job_id"
  end

  create_table "solid_queue_failed_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.text "error"
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_failed_executions_on_job_id", unique: true
  end

  create_table "solid_queue_jobs", force: :cascade do |t|
    t.string "queue_name", null: false
    t.string "class_name", null: false
    t.text "arguments"
    t.integer "priority", default: 0, null: false
    t.string "active_job_id"
    t.datetime "scheduled_at"
    t.datetime "finished_at"
    t.string "concurrency_key"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "batch_id"
    t.index ["active_job_id"], name: "index_solid_queue_jobs_on_active_job_id"
    t.index ["batch_id"], name: "index_solid_queue_jobs_on_batch_id"
    t.index ["class_name"], name: "index_solid_queue_jobs_on_class_name"
    t.index ["finished_at"], name: "index_solid_queue_jobs_on_finished_at"
    t.index ["queue_name", "finished_at"], name: "index_solid_queue_jobs_for_filtering"
    t.index ["scheduled_at", "finished_at"], name: "index_solid_queue_jobs_for_alerting"
  end

  create_table "solid_queue_pauses", force: :cascade do |t|
    t.string "queue_name", null: false
    t.datetime "created_at", null: false
    t.index ["queue_name"], name: "index_solid_queue_pauses_on_queue_name", unique: true
  end

  create_table "solid_queue_processes", force: :cascade do |t|
    t.string "kind", null: false
    t.datetime "last_heartbeat_at", null: false
    t.bigint "supervisor_id"
    t.integer "pid", null: false
    t.string "hostname"
    t.text "metadata"
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.index ["last_heartbeat_at"], name: "index_solid_queue_processes_on_last_heartbeat_at"
    t.index ["name", "supervisor_id"], name: "index_solid_queue_processes_on_name_and_supervisor_id", unique: true
    t.index ["supervisor_id"], name: "index_solid_queue_processes_on_supervisor_id"
  end

  create_table "solid_queue_ready_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.string "queue_name", null: false
    t.integer "priority", default: 0, null: false
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_ready_executions_on_job_id", unique: true
    t.index ["priority", "job_id"], name: "index_solid_queue_poll_all"
    t.index ["queue_name", "priority", "job_id"], name: "index_solid_queue_poll_by_queue"
  end

  create_table "solid_queue_recurring_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.string "task_key", null: false
    t.datetime "run_at", null: false
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_recurring_executions_on_job_id", unique: true
    t.index ["task_key", "run_at"], name: "index_solid_queue_recurring_executions_on_task_key_and_run_at", unique: true
  end

  create_table "solid_queue_recurring_tasks", force: :cascade do |t|
    t.string "key", null: false
    t.string "schedule", null: false
    t.string "command", limit: 2048
    t.string "class_name"
    t.text "arguments"
    t.string "queue_name"
    t.integer "priority", default: 0
    t.boolean "static", default: true, null: false
    t.text "description"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key"], name: "index_solid_queue_recurring_tasks_on_key", unique: true
    t.index ["static"], name: "index_solid_queue_recurring_tasks_on_static"
  end

  create_table "solid_queue_scheduled_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.string "queue_name", null: false
    t.integer "priority", default: 0, null: false
    t.datetime "scheduled_at", null: false
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_scheduled_executions_on_job_id", unique: true
    t.index ["scheduled_at", "priority", "job_id"], name: "index_solid_queue_dispatch_all"
  end

  create_table "solid_queue_semaphores", force: :cascade do |t|
    t.string "key", null: false
    t.integer "value", default: 1, null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["expires_at"], name: "index_solid_queue_semaphores_on_expires_at"
    t.index ["key", "value"], name: "index_solid_queue_semaphores_on_key_and_value"
    t.index ["key"], name: "index_solid_queue_semaphores_on_key", unique: true
  end

  create_table "stage_runs", force: :cascade do |t|
    t.bigint "tenant_id", null: false
    t.bigint "run_id", null: false
    t.string "stage", null: false
    t.string "rung", default: "", null: false
    t.string "status", default: "pending", null: false
    t.integer "attempts", default: 0, null: false
    t.decimal "progress", precision: 5, scale: 2, default: "0.0", null: false
    t.datetime "started_at"
    t.datetime "finished_at"
    t.text "error"
    t.jsonb "metrics", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["run_id", "stage", "rung"], name: "index_stage_runs_on_run_id_and_stage_and_rung", unique: true
    t.index ["run_id"], name: "index_stage_runs_on_run_id"
    t.index ["tenant_id"], name: "index_stage_runs_on_tenant_id"
  end

  create_table "tenants", force: :cascade do |t|
    t.string "public_id", null: false
    t.string "name", null: false
    t.jsonb "config", default: {}, null: false
    t.string "compat_account_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["compat_account_id"], name: "index_tenants_on_compat_account_id", unique: true
    t.index ["name"], name: "index_tenants_on_name", unique: true
    t.index ["public_id"], name: "index_tenants_on_public_id", unique: true
  end

  create_table "usage_events", force: :cascade do |t|
    t.bigint "tenant_id", null: false
    t.bigint "video_id"
    t.string "kind", null: false
    t.decimal "quantity", precision: 18, scale: 3, null: false
    t.datetime "occurred_at", null: false
    t.jsonb "metadata", default: {}, null: false
    t.datetime "created_at", null: false
    t.index ["tenant_id", "kind", "occurred_at"], name: "index_usage_events_on_tenant_id_and_kind_and_occurred_at"
    t.index ["tenant_id"], name: "index_usage_events_on_tenant_id"
    t.index ["video_id"], name: "index_usage_events_on_video_id"
  end

  create_table "videos", force: :cascade do |t|
    t.bigint "tenant_id", null: false
    t.string "public_id", null: false
    t.string "compat_uid", null: false
    t.string "external_ref"
    t.string "status", default: "created", null: false
    t.string "visibility", default: "public", null: false
    t.string "kind", default: "video", null: false
    t.text "source_url"
    t.boolean "has_audio"
    t.decimal "duration_seconds", precision: 12, scale: 3
    t.integer "width"
    t.integer "height"
    t.jsonb "metadata", default: {}, null: false
    t.bigint "current_run_id"
    t.string "error_code"
    t.datetime "playable_at"
    t.datetime "ready_at"
    t.datetime "deleted_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "media_info", default: {}, null: false
    t.index ["compat_uid"], name: "index_videos_on_compat_uid", unique: true
    t.index ["public_id"], name: "index_videos_on_public_id", unique: true
    t.index ["tenant_id", "external_ref"], name: "index_videos_on_tenant_and_external_ref", unique: true, where: "(external_ref IS NOT NULL)"
    t.index ["tenant_id", "status", "id"], name: "index_videos_on_tenant_id_and_status_and_id"
    t.index ["tenant_id"], name: "index_videos_on_tenant_id"
  end

  create_table "webhook_deliveries", force: :cascade do |t|
    t.bigint "tenant_id", null: false
    t.bigint "webhook_endpoint_id", null: false
    t.string "event_id", null: false
    t.string "event", null: false
    t.jsonb "payload", null: false
    t.string "status", default: "pending", null: false
    t.integer "attempts", default: 0, null: false
    t.datetime "next_attempt_at"
    t.integer "last_response_code"
    t.text "last_response_body"
    t.datetime "delivered_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["status", "next_attempt_at"], name: "index_webhook_deliveries_on_status_and_next_attempt_at"
    t.index ["tenant_id"], name: "index_webhook_deliveries_on_tenant_id"
    t.index ["webhook_endpoint_id", "event_id"], name: "index_webhook_deliveries_on_webhook_endpoint_id_and_event_id", unique: true
    t.index ["webhook_endpoint_id"], name: "index_webhook_deliveries_on_webhook_endpoint_id"
  end

  create_table "webhook_endpoints", force: :cascade do |t|
    t.bigint "tenant_id", null: false
    t.string "public_id", null: false
    t.string "kind", default: "native", null: false
    t.string "url", null: false
    t.text "secret", null: false
    t.text "previous_secret"
    t.datetime "previous_secret_expires_at"
    t.string "events", default: [], null: false, array: true
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["public_id"], name: "index_webhook_endpoints_on_public_id", unique: true
    t.index ["tenant_id"], name: "index_webhook_endpoints_on_tenant_id"
  end

  create_table "work_items", force: :cascade do |t|
    t.bigint "tenant_id", null: false
    t.bigint "run_id", null: false
    t.string "stage", null: false
    t.string "rung", default: "", null: false
    t.string "status", default: "blocked", null: false
    t.integer "priority", default: 100, null: false
    t.jsonb "requires", default: [], null: false
    t.jsonb "depends_on", default: [], null: false
    t.jsonb "payload", default: {}, null: false
    t.jsonb "result", default: {}, null: false
    t.integer "attempts", default: 0, null: false
    t.integer "max_attempts", default: 1, null: false
    t.datetime "available_at"
    t.bigint "lease_owner_id"
    t.string "lease_token"
    t.datetime "lease_expires_at"
    t.string "last_error_code"
    t.text "last_error"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "acknowledged_at"
    t.bigint "min_scratch_bytes", default: 0, null: false
    t.index ["lease_expires_at"], name: "index_work_items_on_lease_expires_at", where: "((status)::text = 'leased'::text)"
    t.index ["lease_owner_id"], name: "index_work_items_on_lease_owner_id"
    t.index ["run_id", "stage", "rung"], name: "index_work_items_on_run_id_and_stage_and_rung", unique: true
    t.index ["run_id"], name: "index_work_items_on_run_id"
    t.index ["status", "available_at"], name: "index_work_items_on_status_and_available_at"
    t.index ["tenant_id"], name: "index_work_items_on_tenant_id"
  end

  create_table "workers", force: :cascade do |t|
    t.string "public_id", null: false
    t.string "name", null: false
    t.string "kind", null: false
    t.jsonb "capabilities", default: {}, null: false
    t.string "token_prefix", null: false
    t.string "token_digest", null: false
    t.datetime "last_seen_at"
    t.datetime "disabled_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["name"], name: "index_workers_on_name", unique: true
    t.index ["public_id"], name: "index_workers_on_public_id", unique: true
    t.index ["token_prefix"], name: "index_workers_on_token_prefix", unique: true
  end

  add_foreign_key "api_keys", "tenants"
  add_foreign_key "artifacts", "processing_runs", column: "run_id"
  add_foreign_key "artifacts", "tenants"
  add_foreign_key "artifacts", "videos"
  add_foreign_key "idempotency_keys", "tenants"
  add_foreign_key "processing_runs", "tenants"
  add_foreign_key "processing_runs", "videos"
  add_foreign_key "renditions", "processing_runs", column: "run_id"
  add_foreign_key "renditions", "tenants"
  add_foreign_key "renditions", "videos"
  add_foreign_key "signing_keys", "tenants"
  add_foreign_key "solid_queue_batch_executions", "solid_queue_batches", column: "batch_id", on_delete: :cascade
  add_foreign_key "solid_queue_batch_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_blocked_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_claimed_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_failed_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_ready_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_recurring_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_scheduled_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "stage_runs", "processing_runs", column: "run_id"
  add_foreign_key "stage_runs", "tenants"
  add_foreign_key "usage_events", "tenants"
  add_foreign_key "usage_events", "videos"
  add_foreign_key "videos", "processing_runs", column: "current_run_id"
  add_foreign_key "videos", "tenants"
  add_foreign_key "webhook_deliveries", "tenants"
  add_foreign_key "webhook_deliveries", "webhook_endpoints"
  add_foreign_key "webhook_endpoints", "tenants"
  add_foreign_key "work_items", "processing_runs", column: "run_id"
  add_foreign_key "work_items", "tenants"
  add_foreign_key "work_items", "workers", column: "lease_owner_id"
end
