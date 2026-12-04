module MediaEngine
  # Presigned URLs carry secrets in their query strings. Strip them before logging.
  module Redaction
    URL_KEYS = %w[source_url url].freeze

    module_function

    def redact_url(value)
      return value unless value.is_a?(String) && value.include?("?")

      "#{value.split("?", 2).first}?[REDACTED]"
    end

    def redact_params(params)
      case params
      when Hash
        params.to_h.each_with_object({}) do |(key, value), out|
          out[key] = URL_KEYS.include?(key.to_s) ? redact_url(value) : redact_params(value)
        end
      when Array
        params.map { |value| redact_params(value) }
      else
        params
      end
    end
  end
end
