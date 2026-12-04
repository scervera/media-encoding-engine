# Bearer API keys. A key belongs to one tenant and carries scopes (native, compat).
module ApiKeyAuthentication
  extend ActiveSupport::Concern
  include BearerToken

  LAST_USED_RESOLUTION = 5.minutes

  class_methods do
    def require_api_scope(scope)
      before_action { authenticate_api_key!(scope) }
    end
  end

  private

  def authenticate_api_key!(scope)
    key = ApiKey.authenticate(bearer_token)
    return render_unauthorized unless key
    return render_error(:forbidden, "forbidden", "This key does not have the #{scope} scope") unless key.scope?(scope)

    Current.api_key = key
    Current.tenant = key.tenant
    touch_last_used(key)
  end

  def touch_last_used(key)
    return if key.last_used_at && key.last_used_at > LAST_USED_RESOLUTION.ago

    key.update_column(:last_used_at, Time.current)
  end
end
