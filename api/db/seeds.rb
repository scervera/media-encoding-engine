# Bootstrap: on first boot, seed one tenant from BOOTSTRAP_TENANT_NAME.
# Prints no secrets. API keys are created with `bin/rails engine:api_key:create`.
if (name = ENV["BOOTSTRAP_TENANT_NAME"].presence)
  tenant = Tenant.find_or_create_by!(name: name)
  puts "Bootstrap tenant: #{tenant.name} (#{tenant.public_id})"
end
