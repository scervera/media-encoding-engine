require "net/http"

module Webhooks
  # Posts a signed event. The address is checked and then connected to directly, so DNS
  # cannot change in between. Redirects count as failures.
  class Request
    TIMEOUT = 10
    BODY_LIMIT = 1024

    Result = Struct.new(:code, :body) do
      def success?
        code.to_i.between?(200, 299)
      end
    end

    class << self
      def call(endpoint, body, now: Time.current)
        uri = URI.parse(endpoint.url)
        Timeout.timeout(TIMEOUT) { post(uri, body, signature(endpoint, body, now)) }
      rescue MediaEngine::SourceUrl::Rejected => error
        Rails.logger.warn({ event: "webhook.rejected", endpoint: endpoint.public_id, reason: error.message }.to_json)
        Result.new(nil, error.message)
      rescue Timeout::Error, SocketError, SystemCallError, OpenSSL::SSL::SSLError, EOFError, Net::ProtocolError,
             Net::HTTPBadResponse => error
        Result.new(nil, error.class.name)
      end

      # Both secrets sign while one is being replaced.
      def signature(endpoint, body, now)
        time = now.to_i
        digests = endpoint.signing_secrets.map { |secret| "v1=#{OpenSSL::HMAC.hexdigest("SHA256", secret, "#{time}.#{body}")}" }
        [ "t=#{time}", *digests ].join(",")
      end

      private

      def post(uri, body, signature)
        http = Net::HTTP.new(uri.host, uri.port, nil) # nil: no proxy
        http.ipaddr = MediaEngine::SourceUrl.public_addresses!(uri.host).first unless MediaEngine::SourceUrl.insecure_allowed?
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = http.read_timeout = http.write_timeout = TIMEOUT
        http.max_retries = 0
        request = Net::HTTP::Post.new(uri.request_uri, "Content-Type" => "application/json", "User-Agent" => "media-engine",
                                                       "Engine-Signature" => signature)
        http.start { read(http, request, body) }
      end

      # Keeps the start of the answer and does not wait for the rest.
      def read(http, request, body)
        text = +""
        http.request(request, body) do |response|
          response.read_body do |chunk|
            text << chunk
            return Result.new(response.code.to_i, clean(text)) if text.bytesize >= BODY_LIMIT
          end
          return Result.new(response.code.to_i, clean(text))
        end
      end

      def clean(text)
        text.byteslice(0, BODY_LIMIT).force_encoding("UTF-8").scrub("?").delete("\0")
      end
    end
  end
end
