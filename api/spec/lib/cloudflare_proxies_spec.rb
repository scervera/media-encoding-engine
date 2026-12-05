require "rails_helper"

RSpec.describe MediaEngine::CloudflareProxies do
  around do |example|
    saved = Rack::Request.ip_filter
    described_class.install!
    example.run
  ensure
    Rack::Request.ip_filter = saved
  end

  def ip_for(remote, forwarded)
    Rack::Request.new(Rack::MockRequest.env_for("/", "REMOTE_ADDR" => remote, "HTTP_X_FORWARDED_FOR" => forwarded)).ip
  end

  it "finds the client behind Cloudflare and kamal-proxy" do
    # kamal-proxy (Docker network) received the request from a Cloudflare edge.
    expect(ip_for("172.18.0.2", "203.0.113.9, 162.158.1.20")).to eq("203.0.113.9")
    expect(ip_for("172.18.0.2", "2001:db8::1, 2606:4700::6810:84e5")).to eq("2001:db8::1")
  end

  it "does not trust an address outside Cloudflare's ranges" do
    expect(ip_for("172.18.0.2", "203.0.113.9, 198.51.100.7")).to eq("198.51.100.7")
  end
end
