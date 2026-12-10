# Admin CLI (build spec: "Admin and bootstrap"). Run with `docker compose exec api`
# on the Mac Studio, or `kamal app exec` in production. Secrets are printed once,
# to stdout only, and never logged.
namespace :engine do
  def engine_env!(name)
    ENV[name].presence || abort("#{name} is required")
  end

  def engine_tenant!
    Tenant.find_by!(name: engine_env!("TENANT"))
  rescue ActiveRecord::RecordNotFound
    abort "Tenant #{ENV["TENANT"]} not found"
  end

  def engine_audit(event, **fields)
    Rails.logger.info({ event: event, **fields }.to_json)
  end

  namespace :tenant do
    desc "Create a tenant: engine:tenant:create NAME=iglesium [COMPAT_ACCOUNT_ID=...]"
    task create: :environment do
      tenant = Tenant.create!(name: engine_env!("NAME"), compat_account_id: ENV["COMPAT_ACCOUNT_ID"].presence)
      engine_audit("tenant.created", tenant: tenant.public_id)
      puts "Created tenant #{tenant.name} (#{tenant.public_id})"
    end
  end

  namespace :tenant do
    desc "Set the account id that Stream-compatible calls use: engine:tenant:compat_account TENANT=iglesium COMPAT_ACCOUNT_ID=..."
    task compat_account: :environment do
      tenant = engine_tenant!
      tenant.update!(compat_account_id: engine_env!("COMPAT_ACCOUNT_ID"))
      engine_audit("tenant.compat_account", tenant: tenant.public_id)
      puts "#{tenant.name} answers Stream-compatible calls for account #{tenant.compat_account_id}"
    end

    desc "Transcribe every Stream-compatible copy, for captions: engine:tenant:compat_captions TENANT=iglesium LANGUAGE=auto|en|off"
    task compat_captions: :environment do
      tenant = engine_tenant!
      language = engine_env!("LANGUAGE")
      abort "LANGUAGE must be auto, off or a code such as en" unless language.match?(/\A(auto|off|[a-z]{2,3})\z/)

      config = (tenant.config || {}).except("compat_captions")
      config["compat_captions"] = language unless language == "off"
      tenant.update!(config: config)
      engine_audit("tenant.compat_captions", tenant: tenant.public_id, language: language)
      puts "#{tenant.name}: #{language == "off" ? "copies are not transcribed" : "copies are transcribed (#{language})"}"
    end
  end

  namespace :api_key do
    desc "Create an API key: engine:api_key:create TENANT=iglesium LABEL=iglesium-prod SCOPES=native,compat"
    task create: :environment do
      key, token = ApiKey.issue!(tenant: engine_tenant!, label: engine_env!("LABEL"), scopes: engine_env!("SCOPES").split(","))
      engine_audit("api_key.created", tenant: key.tenant.public_id, prefix: key.prefix, label: key.label, scopes: key.scopes)
      puts "API key #{key.label} (prefix #{key.prefix}, scopes #{key.scopes.join(",")})"
      puts "Store it now; it is not shown again:"
      puts token
    end

    desc "Revoke an API key: engine:api_key:revoke PREFIX=abc123"
    task revoke: :environment do
      key = ApiKey.find_by(prefix: engine_env!("PREFIX")) || abort("API key not found")
      key.revoke!
      engine_audit("api_key.revoked", tenant: key.tenant.public_id, prefix: key.prefix)
      puts "Revoked API key #{key.label} (prefix #{key.prefix})"
    end

    desc "List API keys: engine:api_key:list TENANT=iglesium"
    task list: :environment do
      engine_tenant!.api_keys.order(:created_at).each do |key|
        state = key.revoked_at ? "revoked #{key.revoked_at.iso8601}" : "active"
        puts [ key.prefix, key.label, key.scopes.join(","), state, key.last_used_at&.iso8601 || "never used" ].join("\t")
      end
    end
  end

  namespace :worker do
    desc "Create a worker and print its token: engine:worker:create NAME=mac-studio KIND=mac"
    task create: :environment do
      worker, token = Worker.issue!(name: engine_env!("NAME"), kind: ENV.fetch("KIND", "mac"))
      engine_audit("worker.created", worker: worker.public_id, name: worker.name, kind: worker.kind)
      puts "Worker #{worker.name} (#{worker.public_id}, #{worker.kind})"
      puts "Store it now; it is not shown again:"
      puts token
    end

    desc "Disable a worker: engine:worker:disable NAME=mac-studio"
    task disable: :environment do
      worker = Worker.find_by(name: engine_env!("NAME")) || abort("Worker not found")
      worker.update!(disabled_at: Time.current)
      engine_audit("worker.disabled", worker: worker.public_id)
      puts "Disabled worker #{worker.name}"
    end
  end

  # Stream-compatible signed URLs. Tokens signed with any active key of the tenant work.
  namespace :signing_key do
    desc "Create a signing key and print its private half once: engine:signing_key:rotate TENANT=iglesium"
    task rotate: :environment do
      key, pair = StreamCompat::Keys.generate(engine_tenant!)
      engine_audit("signing_key.created", tenant: key.tenant.public_id, kid: key.key_id)
      puts "Signing key #{key.key_id}. Earlier keys keep working until you revoke them."
      puts "Store the private key now; it is not shown again:"
      puts pair.to_pem
    end

    desc "Import a key in use, read from standard input (JWK or PEM): engine:signing_key:import TENANT=iglesium KID=... < key"
    task import: :environment do
      key = StreamCompat::Keys.import(engine_tenant!, engine_env!("KID"), $stdin.read)
      next puts("#{key.key_id} is already imported; nothing changed") unless key.previously_new_record?

      engine_audit("signing_key.imported", tenant: key.tenant.public_id, kid: key.key_id)
      puts "Imported the public half of #{key.key_id}"
    rescue ArgumentError => error
      abort "Not imported: #{error.message}"
    end

    desc "Revoke a signing key: engine:signing_key:revoke KID=..."
    task revoke: :environment do
      key = SigningKey.active.find_by(key_id: engine_env!("KID")) || abort("Signing key not found")
      StreamCompat::Keys.revoke(key)
      engine_audit("signing_key.revoked", tenant: key.tenant.public_id, kid: key.key_id)
      puts "Revoked #{key.key_id}"
    end
  end

  namespace :compat_webhook do
    desc "Set the Stream-compatible webhook and print its secret: engine:compat_webhook:set TENANT=iglesium URL=https://..."
    task set: :environment do
      tenant = engine_tenant!
      endpoint = tenant.webhook_endpoints.find_or_initialize_by(kind: "stream_compat")
      endpoint.update!(url: engine_env!("URL"), events: %w[video.ready video.failed], active: true)
      engine_audit("compat_webhook.set", tenant: tenant.public_id, endpoint: endpoint.public_id)
      puts "Stream-compatible webhook for #{tenant.name}: #{endpoint.url}"
      puts "Signing secret:"
      puts endpoint.secret
    end
  end

  desc "Print the engine's metrics and failing health checks as JSON"
  task health: :environment do
    checks = Ops::Checks.new
    failures = checks.failures
    puts JSON.pretty_generate(metrics: checks.metrics, failing: failures.map(&:to_h),
                              alerts_firing: OpsAlert.firing.order(:key).pluck(:key))
    exit(1) if failures.any?
  end

  namespace :alerts do
    desc "Send a test alert email to ALERT_EMAIL"
    task test: :environment do
      abort "ALERT_EMAIL is not set" unless Ops::Alerts.recipient
      alert = OpsAlert.create!(key: "test:#{SecureRandom.hex(3)}", summary: "A test alert from engine:alerts:test.",
                               fired_at: Time.current, status: "resolved", resolved_at: Time.current)
      OpsAlertMailer.with(fired: [ alert.id ], reminded: [], resolved: []).summary.deliver_now
      alert.destroy!
      puts "Sent a test alert to #{Ops::Alerts.recipient}"
    end
  end

  namespace :backup do
    desc "Back up the database to the bucket now"
    task run: :environment do
      record = Ops::Backup.new.run!
      puts "Backed up #{record.bytes} bytes to #{record.object_key}"
    end

    desc "Restore the newest backup into a scratch database and check it"
    task verify: :environment do
      record = Ops::Backup.new.verify!
      puts "Restored #{record.object_key} into a scratch database: OK"
    end
  end
end
