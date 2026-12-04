class Current < ActiveSupport::CurrentAttributes
  attribute :api_key, :tenant, :worker
end
