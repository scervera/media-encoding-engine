require "open3"

module Ops
  # Nightly database backup and the restore test that proves a dump can be loaded.
  #
  # Backups go to their own bucket with their own token (BACKUP_BUCKET,
  # BACKUP_ACCESS_KEY_ID, BACKUP_SECRET_ACCESS_KEY), held only by the API. The
  # output bucket's token is also given to every encoding worker, including burst
  # workers in the cloud, and a dump holds webhook secrets and every record.
  # pg_dump and pg_restore come from the API image and must be at least the
  # server's major version.
  class Backup
    class Error < StandardError; end

    SCRATCH_DATABASE = "engine_restore_check".freeze
    # Tables a restored dump must contain for the engine to start from it.
    REQUIRED_TABLES = %w[tenants api_keys videos processing_runs work_items workers signing_keys].freeze

    class << self
      def configured?
        ENV.fetch("BACKUP_ENABLED", "false") == "true"
      end

      def prefix
        ENV.fetch("BACKUP_PREFIX", "backups/")
      end

      def storage
        bucket = ENV.fetch("BACKUP_BUCKET")
        if bucket == MediaEngine::Storage.bucket
          raise Error, "BACKUP_BUCKET must not be the output bucket: workers hold that bucket's token"
        end

        MediaEngine::Storage.new(bucket: bucket, credentials: {
          access_key_id: ENV.fetch("BACKUP_ACCESS_KEY_ID"), secret_access_key: ENV.fetch("BACKUP_SECRET_ACCESS_KEY")
        })
      end

      def keep_days
        Integer(ENV.fetch("BACKUP_KEEP_DAYS", 30))
      end
    end

    def initialize(storage: self.class.storage, now: Time.current)
      @storage = storage
      @now = now
    end

    # Streams pg_dump's custom format straight into a multipart upload, so the
    # dump never needs local disk.
    def run!
      record = DatabaseBackup.create!(started_at: @now)
      key = "#{self.class.prefix}engine-#{@now.utc.strftime('%Y%m%dT%H%M%SZ')}.dump"
      bytes = 0
      error = nil
      Open3.popen3(pg_env, "pg_dump", "--format=custom", "--no-owner", "--no-privileges") do |stdin, stdout, stderr, wait|
        stdin.close
        errors = Thread.new { stderr.read }
        # Two threads of 8 MB parts keep the upload's memory small on a 2 GB server.
        Aws::S3::TransferManager.new(client: @storage.client).upload_stream(
          bucket: @storage.bucket, key: key, content_type: "application/octet-stream",
          part_size: 8.megabytes, thread_count: 2
        ) do |upload|
          upload.binmode # Rails sets a default internal encoding, which would transcode the dump
          while (chunk = stdout.read(1.megabyte))
            upload.write(chunk)
            bytes += chunk.bytesize
          end
        end
        error = errors.value.strip unless wait.value.success?
      end
      raise Error, "pg_dump failed: #{error}" if error

      record.update!(status: "succeeded", object_key: key, bytes: bytes, finished_at: Time.current)
      prune!
      log(:info, "backup.succeeded", key: key, bytes: bytes)
      record
    rescue StandardError => e
      discard_partial(key)
      record&.update!(status: "failed", error: e.message.truncate(2000), finished_at: Time.current)
      log(:error, "backup.failed", error: e.message)
      raise
    end

    # Restores the newest backup into a scratch database, checks it, and drops it.
    def verify!(record = DatabaseBackup.succeeded.order(:finished_at).last)
      raise Error, "no successful backup to verify" unless record

      Dir.mktmpdir("restore") do |dir|
        path = File.join(dir, "backup.dump")
        @storage.client.get_object(bucket: @storage.bucket, key: record.object_key, response_target: path)
        with_scratch_database do
          run_tool!("pg_restore", "--no-owner", "--no-privileges", "--exit-on-error", "--dbname", SCRATCH_DATABASE, path)
          tables = scratch_tables
          missing = REQUIRED_TABLES - tables
          raise Error, "the restored database lacks #{missing.join(', ')}" if missing.any?
        end
      end
      record.update!(verified_at: Time.current, verify_error: nil)
      log(:info, "backup.verified", key: record.object_key)
      record
    rescue StandardError => e
      record&.update!(verify_error: e.message.truncate(2000))
      log(:error, "backup.verify_failed", error: e.message)
      raise
    end

    private

    # A failed upload_stream aborts its multipart upload, but a dump whose pg_dump
    # failed after uploading is complete and wrong: remove it.
    def discard_partial(key)
      @storage.delete(key) if key
    rescue StandardError
      nil
    end

    def prune!
      cutoff = @now - self.class.keep_days.days
      @storage.client.list_objects_v2(bucket: @storage.bucket, prefix: self.class.prefix).each do |page|
        old = page.contents.select { |o| o.last_modified < cutoff && o.key.end_with?(".dump") }
        next if old.empty?

        @storage.client.delete_objects(bucket: @storage.bucket,
                                       delete: { objects: old.map { |o| { key: o.key } }, quiet: true })
      end
    end

    def with_scratch_database
      connection = ActiveRecord::Base.connection
      quoted = connection.quote_table_name(SCRATCH_DATABASE)
      connection.execute("DROP DATABASE IF EXISTS #{quoted}")
      connection.execute("CREATE DATABASE #{quoted}")
      yield
    ensure
      connection&.execute("DROP DATABASE IF EXISTS #{quoted}") if quoted
    end

    def scratch_tables
      out = run_tool!("psql", "--dbname", SCRATCH_DATABASE, "--tuples-only", "--no-align",
                      "--command", "SELECT tablename FROM pg_tables WHERE schemaname = 'public'")
      out.split("\n").map(&:strip)
    end

    def run_tool!(*command)
      out, err, status = Open3.capture3(pg_env.merge("PGDATABASE" => SCRATCH_DATABASE), *command)
      raise Error, "#{command.first} failed: #{err.strip.truncate(1000)}" unless status.success?

      out
    end

    # Connection settings as libpq variables, so the password never appears in a
    # process list.
    def pg_env
      config = ActiveRecord::Base.connection_db_config.configuration_hash
      {
        "PGHOST" => config[:host], "PGPORT" => config[:port]&.to_s, "PGUSER" => config[:username],
        "PGPASSWORD" => config[:password], "PGDATABASE" => config[:database]
      }.compact
    end

    def log(level, event, **fields)
      Rails.logger.public_send(level, { event: event, **fields }.to_json)
    end
  end
end
