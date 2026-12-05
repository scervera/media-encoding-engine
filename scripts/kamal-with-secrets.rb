# Runs Kamal with the production secrets loaded from a file outside the
# repository. api/bin/kamal and worker/bin/kamal call it from their directory.
#
# The file (MEDIA_ENGINE_SECRETS, default .env.production in the project root,
# which git and Docker builds ignore) is either the .env file 1Password
# Environments mounts or one you keep with chmod 600. api/.env.production.example lists every name.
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
# more than "no PEM data". The certificate must also cover the proxy's host in
# config/deploy.yml, or Cloudflare answers 526 after the deploy. Tests: scripts/test/kamal_with_secrets_test.rb.
require "erb"
require "openssl"
require "yaml"

module SecretsFile
  class Error < StandardError; end

  DEFAULT_PATH = File.expand_path("../.env.production", __dir__).freeze
  QUOTES = [ "'", '"' ].freeze
  PEM_BLOCK = /-----BEGIN ([A-Z0-9 ]+)-----(.*?)-----END \1-----/m

  module_function

  def path
    ENV["MEDIA_ENGINE_SECRETS"].to_s.empty? ? DEFAULT_PATH : ENV["MEDIA_ENGINE_SECRETS"]
  end

  # Reads, parses and checks the file; returns the values for Kamal.
  def load(path)
    raise Error, "Missing #{path}. See docs/runbooks/production.md, \"Secrets file\"." unless File.exist?(path)
    # 1Password mounts its file as a named pipe that it guards itself; a regular
    # file must be readable only by you.
    if File.file?(path) && (File.stat(path).mode & 0o077) != 0
      raise Error, "#{path} must be readable only by you: chmod 600 \"#{path}\""
    end

    text = File.read(path)
    if text.strip.empty?
      raise Error, "#{path} is empty. If it is the 1Password mount, unlock 1Password and allow " \
                   "access when it asks, then run the command again."
    end
    values = parse(text)
    values.each_key.select { _1.end_with?("_PEM") }.each do |name|
      next if values[name].empty?

      values[name] = normalize_pem(values[name])
    rescue Error => e
      raise Error, "#{name} #{e.message}"
    end
    check_certificate_pairs(values)
    values
  end

  # Messages name the line, never its content: it may be part of a key.
  def parse(text)
    values = {}
    lines = text.lines.map(&:chomp)
    number = 0
    take = lambda do
      number += 1
      lines.shift
    end
    until lines.empty?
      line = take.call
      next if line.strip.empty? || line.lstrip.start_with?("#")

      name, value = line.sub(/\A\s*export\s+/, "").split("=", 2)
      raise Error, "line #{number} of the secrets file has no '=' and doesn't continue a value" if value.nil?

      name = name.strip
      value = value.strip
      quote = value[0]
      if QUOTES.include?(quote)
        # A quoted value may span real lines: read on to the closing quote.
        closed = ->(v) { v.length > 1 && v.end_with?(quote) }
        value += "\n" + take.call.rstrip until closed.call(value) || lines.empty?
        raise Error, "#{name} has no closing #{quote}" unless closed.call(value)
      elsif (label = value[/\A-----BEGIN ([A-Z0-9 ]+)-----/, 1])
        # 1Password writes a PEM unquoted with its real line breaks: read on to
        # the last END line of the value (a chain has several blocks).
        until_end = lambda do
          value += "\n" + take.call.strip until value.end_with?("-----END #{label}-----") || lines.empty?
        end
        until_end.call
        raise Error, "#{name} has no -----END #{label}----- line. #{repaste_hint}" unless value.end_with?("-----END #{label}-----")

        while (next_label = lines.first.to_s.strip[/\A-----BEGIN ([A-Z0-9 ]+)-----/, 1])
          label = next_label
          value += "\n" + take.call.strip
          until_end.call
          raise Error, "#{name} has no -----END #{label}----- line. #{repaste_hint}" unless value.end_with?("-----END #{label}-----")
        end
      end
      values[name] = unquote(value)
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

  # Secret name of each proxy certificate in a Kamal config, with the hosts it
  # must serve. Read after the secrets are in ENV, since the config's ERB may use
  # them. A config Kamal can't read either is left for Kamal to report.
  def proxy_certificates(config_path)
    return {} unless File.exist?(config_path)

    config = YAML.safe_load(ERB.new(File.read(config_path)).result, aliases: true) || {}
    proxy = config["proxy"]
    name = proxy.is_a?(Hash) && proxy["ssl"].is_a?(Hash) ? proxy["ssl"]["certificate_pem"] : nil
    return {} unless name

    { name => Array(proxy["hosts"] || proxy["host"]).map(&:to_s) }
  rescue KeyError, NameError, Psych::Exception
    {}
  end

  def check_hosts(values, certificates)
    certificates.each do |name, hosts|
      raise Error, "#{name} must be set: config/deploy.yml uses it for #{hosts.join(', ')}" if values[name].to_s.empty?

      cert = OpenSSL::X509::Certificate.new(values[name])
      missed = hosts.reject { OpenSSL::SSL.verify_certificate_identity(cert, _1) }
      next if missed.empty?

      raise Error, "#{name} doesn't cover #{missed.join(', ')}; it covers #{certificate_names(cert).join(', ')}"
    end
  end

  def certificate_names(cert)
    san = cert.extensions.find { _1.oid == "subjectAltName" }
    names = san ? san.value.scan(/DNS:([^,\s]+)/).flatten : []
    names.empty? ? [ cert.subject.to_a.find { _1[0] == "CN" }&.at(1) || "no names" ] : names
  end

  def repaste_hint
    'Copy it again from the original (docs/runbooks/production.md, "Secrets file").'
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    values = SecretsFile.load(SecretsFile.path)
    ENV.update(values)
    SecretsFile.check_hosts(values, SecretsFile.proxy_certificates("config/deploy.yml"))
  rescue SecretsFile::Error => e
    abort e.message
  end
  exec "kamal", *ARGV
end
