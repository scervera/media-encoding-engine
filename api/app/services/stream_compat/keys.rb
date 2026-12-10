module StreamCompat
  # Public signing keys. The edge Worker reads them from keys/{kid}.json in the bucket.
  # Only the public half of a key is ever kept.
  module Keys
    module_function

    def generate(tenant)
      pair = OpenSSL::PKey::RSA.new(2048)
      [ store(tenant, SecureRandom.hex(16), public_jwk(pair), "generated"), pair ]
    end

    # key: a JWK or a PEM, public or private, plain or in base64, as Cloudflare hands them out.
    # Importing the same key again returns the stored one: check previously_new_record?.
    def import(tenant, key_id, key)
      raise ArgumentError, "bad key id" unless key_id.match?(/\A[\w-]{1,128}\z/)

      jwk = parse(key)
      existing = SigningKey.find_by(key_id: key_id)
      return store(tenant, key_id, jwk, "imported") unless existing
      raise ArgumentError, "#{key_id} was revoked, and its id cannot be used again" if existing.deleted_at
      raise ArgumentError, "#{key_id} is already in use with a different key" unless existing.tenant_id == tenant.id && existing.public_jwk == jwk

      existing
    end

    def revoke(key)
      MediaEngine::Storage.default.delete(path(key.key_id))
      key.update!(deleted_at: Time.current)
    end

    def store(tenant, key_id, jwk, source)
      SigningKey.transaction do
        key = SigningKey.create!(tenant: tenant, key_id: key_id, public_jwk: jwk, source: source)
        MediaEngine::Storage.default.put(path(key_id), { tenant_id: tenant.public_id, jwk: jwk }.to_json,
                                         cache_control: Playback::Index::CACHE_CONTROL)
        key
      end
    end

    def path(key_id)
      "#{MediaEngine::Storage.prefix}keys/#{key_id}.json"
    end

    def parse(text)
      text = text.strip
      text = Base64.decode64(text) unless text.start_with?("{", "-----BEGIN")
      return public_jwk(OpenSSL::PKey::RSA.new(text)) if text.include?("-----BEGIN")

      jwk = JSON.parse(text)
      raise ArgumentError, "not an RSA key" unless jwk["kty"] == "RSA" && jwk["n"].present? && jwk["e"].present?

      jwk.slice("kty", "n", "e")
    rescue JSON::ParserError, OpenSSL::PKey::PKeyError
      raise ArgumentError, "neither a JWK nor a PEM" # without the text: it may be a private key
    end

    def public_jwk(key)
      number = ->(value) { Base64.urlsafe_encode64(value.to_s(2), padding: false) }
      { "kty" => "RSA", "n" => number.(key.n), "e" => number.(key.e) }
    end
  end
end
