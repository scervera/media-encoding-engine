# See MediaEngine::CloudflareProxies. Rails' request.remote_ip uses
# config.action_dispatch.trusted_proxies, set in config/environments/production.rb.
# Initializers cannot autoload lib/, so it is required directly.
require_relative "../../lib/media_engine/cloudflare_proxies"

MediaEngine::CloudflareProxies.install! if MediaEngine::CloudflareProxies.enabled?
