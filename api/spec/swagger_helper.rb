# frozen_string_literal: true

require "rails_helper"

# rswag generates docs/openapi.json (at the repo root) from the request specs.
# Regenerate with: bin/rails rswag:specs:swaggerize
RSpec.configure do |config|
  config.openapi_root = Rails.root.join("..", "docs").to_s

  error_schema = {
    type: :object,
    required: %w[error],
    properties: {
      error: {
        type: :object,
        required: %w[code message],
        properties: {
          code: { type: :string },
          message: { type: :string },
          details: { nullable: true }
        }
      }
    }
  }

  config.openapi_specs = {
    "openapi.json" => {
      openapi: "3.0.3",
      info: {
        title: "Media Encoding Engine API",
        version: "v1",
        description: "Native API (/v1), worker protocol (/internal/v1) and health endpoints. " \
                     "POST requests accept an Idempotency-Key header, honored for 24 hours."
      },
      servers: [ { url: "https://{host}", variables: { host: { default: "engine.example.com" } } } ],
      components: {
        securitySchemes: {
          api_key: { type: :http, scheme: :bearer, description: "API key (scopes: native, compat)" },
          worker_token: { type: :http, scheme: :bearer, description: "Worker token; reaches /internal/v1 only" }
        },
        schemas: { error: error_schema }
      },
      paths: {}
    }
  }

  config.openapi_format = :json
end
