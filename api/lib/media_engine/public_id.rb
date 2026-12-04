require "securerandom"

module MediaEngine
  # Public ids are prefixed random strings (vid_..., run_...), never sequential integers.
  module PublicId
    ALPHABET = ("0".."9").to_a + ("a".."z").to_a

    def self.generate(prefix, length: 16)
      "#{prefix}_#{Array.new(length) { ALPHABET[SecureRandom.random_number(ALPHABET.size)] }.join}"
    end
  end
end
