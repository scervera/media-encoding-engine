require "ipaddr"

module MediaEngine
  # In production the API sits behind Cloudflare's proxy (engine.iglesium.com),
  # then kamal-proxy. Requests then arrive with Cloudflare's address last in
  # X-Forwarded-For. Trusting Cloudflare's ranges makes request.ip the real client,
  # which the rate limits and the failed-login ban key on. Without this they would
  # count, and ban, a whole Cloudflare edge.
  #
  # Ranges from https://www.cloudflare.com/ips-v4 and /ips-v6, fetched 2026-12-05.
  # Turned on with TRUST_CLOUDFLARE_PROXIES=true.
  module CloudflareProxies
    RANGES = %w[
      173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18
      108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17
      162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22
      2400:cb00::/32 2606:4700::/32 2803:f800::/32 2405:b500::/32 2405:8100::/32
      2a06:98c0::/29 2c0f:f248::/32
    ].map { |range| IPAddr.new(range) }.freeze

    def self.enabled?
      ENV.fetch("TRUST_CLOUDFLARE_PROXIES", "false") == "true"
    end

    def self.include?(ip)
      address = IPAddr.new(ip.to_s)
      RANGES.any? { |range| range.include?(address) }
    rescue IPAddr::Error
      false
    end

    # Rack's own check (private and loopback addresses) plus Cloudflare.
    def self.install!
      default = Rack::Request.ip_filter
      Rack::Request.ip_filter = ->(ip) { default.call(ip) || include?(ip) }
    end
  end
end
