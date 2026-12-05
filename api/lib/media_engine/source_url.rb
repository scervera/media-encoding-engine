require "ipaddr"
require "resolv"
require "timeout"

module MediaEngine
  # Checks a source URL before the engine stores it (build spec: "Security").
  # https only, and the host must resolve only to public addresses. Workers repeat
  # the address check when they connect, so DNS cannot change between check and use.
  #
  # ALLOW_INSECURE_SOURCE_URLS=true (dev and CI only) permits http and private
  # addresses, so sources can come from Garage on the Compose network.
  module SourceUrl
    class Rejected < StandardError; end

    BLOCKED_RANGES = %w[
      0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12
      192.0.0.0/24 192.0.2.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24
      203.0.113.0/24 224.0.0.0/4 240.0.0.0/4 255.255.255.255/32
      ::/128 ::1/128 ::ffff:0:0/96 64:ff9b::/96 64:ff9b:1::/48 100::/64 2001::/32 2001:db8::/32 2002::/16 fc00::/7 fe80::/10 ff00::/8
    ].map { |range| IPAddr.new(range) }.freeze

    MAX_LENGTH = 8192
    RESOLVE_TIMEOUT = 5

    module_function

    def insecure_allowed?
      ENV["ALLOW_INSECURE_SOURCE_URLS"] == "true"
    end

    def validate!(url, resolver: method(:resolve))
      raise Rejected, "source_url is required" if url.blank?
      raise Rejected, "source_url is too long" if url.length > MAX_LENGTH

      uri = URI.parse(url)
      allowed_schemes = insecure_allowed? ? %w[https http] : %w[https]
      raise Rejected, "source_url must use https" unless allowed_schemes.include?(uri.scheme)
      raise Rejected, "source_url must have a host" if uri.host.blank?
      raise Rejected, "source_url must not contain credentials" if uri.userinfo
      return uri if insecure_allowed?

      public_addresses!(uri.host, resolver: resolver)
      uri
    rescue URI::InvalidURIError
      raise Rejected, "source_url is not a valid URL"
    end

    # The host's addresses, all of them public. Webhooks use this too.
    def public_addresses!(host, resolver: method(:resolve))
      addresses = resolver.call(host)
      raise Rejected, "the URL's host does not resolve" if addresses.empty?
      raise Rejected, "the URL resolves to a private or reserved address" if addresses.any? { |address| blocked?(address) }

      addresses
    end

    def blocked?(address)
      ip = IPAddr.new(address.to_s)
      ip = ip.native if ip.ipv4_mapped? || ip.ipv4_compat?
      BLOCKED_RANGES.any? { |range| range.family == ip.family && range.include?(ip) }
    rescue IPAddr::InvalidAddressError
      true
    end

    def resolve(host)
      return [ host ] if (IPAddr.new(host) rescue nil)

      Timeout.timeout(RESOLVE_TIMEOUT) { Resolv.getaddresses(host) }
    rescue Timeout::Error
      []
    end
  end
end
