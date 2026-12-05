module Playback
  # Native playback tokens: "<expiry>.<signature>" over the video, the run and the
  # expiry. The edge Worker checks them (edge/src/auth.ts). The first secret signs; the
  # ones after it are still accepted while a secret is being replaced.
  module Token
    DEFAULT_TTL = 6.hours

    module_function

    def mint(video, run, expires_at)
      expiry = expires_at.to_i
      data = [ video.public_id, run.public_id, expiry ].join(".")
      "#{expiry}.#{Base64.urlsafe_encode64(OpenSSL::HMAC.digest("SHA256", secret, data), padding: false)}"
    end

    # For Stream-style URLs, where the token takes the place of the uid. Clients treat it
    # as opaque. It is signed with the same secrets, so no private key has to be stored.
    def mint_jwt(video, expires_at, not_before: nil)
      claims = { sub: video.compat_uid, kid: "engine", exp: expires_at.to_i, nbf: not_before }.compact
      signed = [ { alg: "HS256", kid: "engine" }, claims ].map { |part| Base64.urlsafe_encode64(part.to_json, padding: false) }.join(".")
      "#{signed}.#{Base64.urlsafe_encode64(OpenSSL::HMAC.digest("SHA256", secret, signed), padding: false)}"
    end

    def secret
      ENV.fetch("PLAYBACK_TOKEN_SECRETS").split(",").first.presence || raise("PLAYBACK_TOKEN_SECRETS is empty")
    end
  end
end
