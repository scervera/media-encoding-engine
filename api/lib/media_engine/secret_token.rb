require "openssl"
require "securerandom"

module MediaEngine
  # Bearer secrets (API keys, worker tokens) look like "<kind>_<prefix>_<secret>".
  # Only the prefix (for lookup) and a SHA-256 digest of the whole token are stored.
  # The token itself is shown once, at creation.
  module SecretToken
    Parsed = Struct.new(:kind, :prefix, :token, keyword_init: true)

    module_function

    def generate(kind)
      prefix = SecureRandom.alphanumeric(10).downcase
      token = "#{kind}_#{prefix}_#{SecureRandom.alphanumeric(40)}"
      [ prefix, token, digest(token) ]
    end

    def parse(token)
      kind, prefix, secret = token.to_s.split("_", 3)
      return nil if [ kind, prefix, secret ].any?(&:blank?)

      Parsed.new(kind: kind, prefix: prefix, token: token)
    end

    def digest(token)
      OpenSSL::Digest::SHA256.hexdigest(token)
    end

    def matches?(token, stored_digest)
      ActiveSupport::SecurityUtils.secure_compare(digest(token), stored_digest.to_s)
    end
  end
end
