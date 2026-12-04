require "swagger_helper"

RSpec.describe "Health", type: :request do
  path "/healthz" do
    get "Liveness" do
      tags "Health"
      produces "application/json"
      response "200", "alive" do
        schema type: :object, properties: { status: { type: :string } }, required: %w[status]
        run_test!
      end
    end
  end

  path "/readyz" do
    get "Readiness (database, and storage when READYZ_CHECK_STORAGE=true)" do
      tags "Health"
      produces "application/json"
      response "200", "ready" do
        schema type: :object, properties: { status: { type: :string } }
        run_test!
      end

      response "503", "not ready" do
        before { allow(ActiveRecord::Base).to receive(:connection).and_raise(ActiveRecord::ConnectionNotEstablished) }
        run_test!
      end
    end
  end
end
