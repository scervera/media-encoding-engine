module V1
  # Native API: JSON over HTTPS, Bearer API key with the "native" scope.
  class BaseController < ApplicationController
    include ApiKeyAuthentication
    include CursorPagination

    # Authentication must run first: idempotency keys are scoped to the tenant.
    require_api_scope :native
    include IdempotentRequests
  end
end
