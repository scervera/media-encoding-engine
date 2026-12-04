module V1
  # GET /v1/tenant: the tenant the key belongs to. Lets a client check its key.
  class TenantsController < BaseController
    def show
      tenant = Current.tenant
      render json: {
        id: tenant.public_id,
        name: tenant.name,
        defaults: tenant.effective_config.slice("max_height", "first_rung"),
        key: { label: Current.api_key.label, scopes: Current.api_key.scopes }
      }
    end
  end
end
