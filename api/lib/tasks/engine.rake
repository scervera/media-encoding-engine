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

  namespace :signing_key do
    desc "Rotate the Stream-compatible signing key (built in M7)"
    task rotate: :environment do
      abort "engine:signing_key:rotate is built in M7 (Stream-compatible API)"
    end

    desc "Import an existing public JWK (built in M7): engine:signing_key:import TENANT=... KID=... JWK=..."
    task import: :environment do
      abort "engine:signing_key:import is built in M7 (Stream-compatible API)"
    end
  end

  namespace :compat_webhook do
    desc "Set the Stream-compatible webhook URL (built in M7)"
    task set: :environment do
      abort "engine:compat_webhook:set is built in M7 (Stream-compatible API)"
    end
  end
end
