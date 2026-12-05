# Rate limits by API key and by IP (build spec: "Security").
class Rack::Attack
  # Counters live in Rails.cache. With more than one web host, point Rails.cache at a
  # shared store so limits apply across hosts.
  LIMIT_PER_KEY = ENV.fetch("RATE_LIMIT_PER_KEY_PER_MINUTE", 600).to_i
  LIMIT_PER_IP = ENV.fetch("RATE_LIMIT_PER_IP_PER_MINUTE", 300).to_i
  LIMIT_FAILED_AUTH = ENV.fetch("RATE_LIMIT_FAILED_AUTH_PER_MINUTE", 20).to_i

  HEALTH_PATHS = %w[/healthz /readyz].freeze

  def self.token_prefix(request)
    header = request.get_header("HTTP_AUTHORIZATION").to_s
    return nil unless header.start_with?("Bearer ")

    MediaEngine::SecretToken.parse(header.delete_prefix("Bearer ").strip)&.prefix
  end

  safelist("health") { |request| HEALTH_PATHS.include?(request.path) }

  throttle("requests/key", limit: LIMIT_PER_KEY, period: 60) { |request| token_prefix(request) }
  throttle("requests/ip", limit: LIMIT_PER_IP, period: 60) { |request| request.ip unless token_prefix(request) }

  # Bursts of failed auth from one IP are blocked for a while. Controllers record
  # each failure (record_failed_auth); the blocklist checks the resulting ban.
  FAILED_AUTH_OPTIONS = { maxretry: LIMIT_FAILED_AUTH, findtime: 60, bantime: 600 }.freeze

  def self.record_failed_auth(ip)
    Rack::Attack::Fail2Ban.filter("auth:#{ip}", FAILED_AUTH_OPTIONS) { true }
  end

  blocklist("failed-auth/ip") { |request| Rack::Attack::Fail2Ban.banned?("auth:#{request.ip}") }

  self.throttled_responder = lambda do |_request|
    body = { error: { code: "rate_limited", message: "Too many requests", details: nil } }.to_json
    [ 429, { "Content-Type" => "application/json", "Retry-After" => "60" }, [ body ] ]
  end
  self.blocklisted_responder = lambda do |request|
    Rails.logger.warn({ event: "auth_blocked", ip: request.ip }.to_json)
    body = { error: { code: "rate_limited", message: "Too many requests", details: nil } }.to_json
    [ 429, { "Content-Type" => "application/json", "Retry-After" => "600" }, [ body ] ]
  end
end
