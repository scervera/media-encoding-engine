# Runs Kamal with the production secrets loaded from a file outside the
# repository. api/bin/kamal and worker/bin/kamal call it from their directory.
#
# The file (MEDIA_ENGINE_SECRETS, default ~/.config/media-engine/production.env)
# is either one you keep with chmod 600 or the .env file 1Password Environments
# mounts. api/.env.production.example lists every name.
#
# It is parsed here rather than sourced by a shell: plain KEY=value lines, values
# optionally in single or double quotes, nothing expanded or run. Password
# managers write values unquoted, and a shell would split a value at its spaces
# or drop its backslashes.
#
# PEM values (*_PEM) often arrive flattened from a single-line field: on one
# line, with a literal \n or a space where each line break was. They are rebuilt
# here, and the certificate and key are checked with OpenSSL before Kamal runs:
# kamal-proxy only rejects a bad one after the new app has booted, and says no
# more than "no PEM data". Tests: scripts/test/kamal_with_secrets_test.rb.
require "openssl"

module SecretsFile
  class Error < StandardError; end

  DEFAULT_PATH = "~/.config/media-engine/production.env".freeze
  QUOTES = [ "'", '"' ].freeze
  PEM_BLOCK = /-----BEGIN ([A-Z0-9 ]+)-----(.*?)-----END \1-----/m

  module_function

  def path
    ENV.fetch("MEDIA_ENGINE_SECRETS", File.expand_path(DEFAULT_PATH))
  end

  # Reads, parses and checks the file; returns the values for Kamal.
  def load(path)
    raise Error, "Missing #{path}. See docs/runbooks/production.md, \"Secrets file\"." unless File.exist?(path)
    # 1Password mounts its file as a named pipe that it guards itself; a regular
    # file must be readable only by you.
    if File.file?(path) && (File.stat(path).mode & 0o077) != 0
      raise Error, "#{path} must be readable only by you: chmod 600 \"#{path}\""
    end

    values = parse(File.read(path))
    values.each_key.select { _1.end_with?("_PEM") }.each do |name|
      next if values[name].empty?

      values[name] = normalize_pem(values[name])
    rescue Error => e
      raise Error, "#{name} #{e.message}"
    end
    check_certificate_pairs(values)
    values
  end

  def parse(text)
    values = {}
    lines = text.lines
    until lines.empty?
      line = lines.shift.chomp
      next if line.strip.empty? || line.lstrip.start_with?("#")

      name, value = line.sub(/\A\s*export\s+/, "").split("=", 2)
      raise Error, "a line in the secrets file has no '=' (#{name.to_s.strip[0, 40]})" if value.nil?

      # A quoted value may also span real lines: read on to the closing quote.
      value = value.strip
      quote = value[0]
      if QUOTES.include?(quote)
        closed = ->(v) { v.length > 1 && v.end_with?(quote) }
        value += "\n" + lines.shift.chomp.rstrip until closed.call(value) || lines.empty?
        raise Error, "#{name.strip} has no closing #{quote}" unless closed.call(value)
      end
      values[name.strip] = unquote(value)
    end
    values
  end

  def unquote(value)
    value = value.strip
    return value unless value.length >= 2 && value[0] == value[-1] && QUOTES.include?(value[0])

    inner = value[1..-2]
    value[0] == '"' ? inner.gsub('\\"', '"') : inner
  end

  # Rebuilds each BEGIN/END block: the body's whitespace and literal \n are
  # dropped, and the base64 rewrapped at 64 characters. A block with headers
  # (an old-style encrypted key) can't be rebuilt from one line, and is refused.
  def normalize_pem(value)
    pem = value
    pem = unquote(pem) while pem.length >= 2 && pem[0] == pem[-1] && QUOTES.include?(pem[0])
    pem = pem.gsub("\\n", "\n").delete("\r")
    blocks = pem.scan(PEM_BLOCK)
    raise Error, "isn't a PEM block (-----BEGIN ...----- to -----END ...-----). #{repaste_hint}" if blocks.empty?
    raise Error, "has text outside its PEM blocks. #{repaste_hint}" unless pem.gsub(PEM_BLOCK, "").strip.empty?

    blocks.map do |label, body|
      raise Error, "is an encrypted key. Use the unencrypted key Cloudflare gave you." if body.include?("ENCRYPTED")
      raise Error, "has PEM headers, which a one-line value can't keep. #{repaste_hint}" if body.include?(":")

      base64 = body.gsub(/\s+/, "")
      raise Error, "has characters that aren't base64 in its #{label} block. #{repaste_hint}" unless
        base64.match?(%r{\A[A-Za-z0-9+/]+={0,2}\z})

      "-----BEGIN #{label}-----\n#{base64.scan(/.{1,64}/).join("\n")}\n-----END #{label}-----\n"
    end.join
  end

  # X_CERTIFICATE_PEM and X_PRIVATE_KEY_PEM must both be set, readable, unexpired
  # and belong together. Nothing from either value goes into a message.
  def check_certificate_pairs(values, now: Time.now)
    values.each_key.select { _1.end_with?("_CERTIFICATE_PEM") }.each do |cert_name|
      key_name = cert_name.sub(/_CERTIFICATE_PEM\z/, "_PRIVATE_KEY_PEM")
      cert_pem = values[cert_name].to_s
      key_pem = values[key_name].to_s
      next if cert_pem.empty? && key_pem.empty?
      raise Error, "#{cert_name} and #{key_name} must both be set" if cert_pem.empty? || key_pem.empty?

      cert = read_certificate(cert_name, cert_pem)
      key = read_key(key_name, key_pem)
      raise Error, "#{key_name} isn't the key of #{cert_name}: they come from different certificates" unless
        cert.check_private_key(key)
      raise Error, "#{cert_name} expired on #{cert.not_after.utc.strftime('%Y-%m-%d')}" if cert.not_after < now
    end
  end

  def read_certificate(name, pem)
    blocks = pem.scan(PEM_BLOCK).map(&:first)
    raise Error, "#{name} holds no CERTIFICATE block" unless blocks.include?("CERTIFICATE")

    OpenSSL::X509::Certificate.new(pem)
  rescue OpenSSL::X509::CertificateError
    raise Error, "#{name} can't be read as a certificate. #{repaste_hint}"
  end

  # The empty passphrase keeps OpenSSL from prompting for one on the terminal.
  def read_key(name, pem)
    raise Error, "#{name} is an encrypted key. Use the unencrypted key Cloudflare gave you." if
      pem.include?("ENCRYPTED")

    raise Error, "#{name} holds no PRIVATE KEY block" unless
      pem.scan(PEM_BLOCK).any? { |label, _| label.end_with?("PRIVATE KEY") }

    OpenSSL::PKey.read(pem, "")
  rescue OpenSSL::PKey::PKeyError
    raise Error, "#{name} can't be read as a private key. #{repaste_hint}"
  end

  def repaste_hint
    'Copy it again from the original (docs/runbooks/production.md, "Secrets file").'
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    ENV.update(SecretsFile.load(SecretsFile.path))
  rescue SecretsFile::Error => e
    abort e.message
  end
  exec "kamal", *ARGV
end
