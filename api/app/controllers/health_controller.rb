# Liveness and readiness. Unauthenticated and return no data.
class HealthController < ApplicationController
  def show
    render json: { status: "ok" }
  end

  def ready
    checks = { database: database_ready? }
    checks[:storage] = MediaEngine::Storage.default.reachable? if ENV["READYZ_CHECK_STORAGE"] == "true"
    ok = checks.values.all?
    render json: { status: ok ? "ok" : "unavailable" }, status: ok ? :ok : :service_unavailable
  end

  private

  def database_ready?
    ActiveRecord::Base.connection.select_value("SELECT 1") == 1
  rescue StandardError
    false
  end
end
