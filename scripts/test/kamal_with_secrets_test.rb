# Tests for scripts/kamal-with-secrets.rb, with real throwaway certificates.
# Run: ruby scripts/test/kamal_with_secrets_test.rb
require "minitest/autorun"
require "tmpdir"
require_relative "../kamal-with-secrets"

class KamalWithSecretsTest < Minitest::Test
  def self.certificate(key, not_after: Time.now + 86_400, names: nil)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = rand(1 << 64)
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=engine.test")
    cert.public_key = key.public_key
    cert.not_before = Time.now - 86_400 * 2
    cert.not_after = not_after
    if names
      extensions = OpenSSL::X509::ExtensionFactory.new(nil, cert)
      cert.add_extension(extensions.create_extension("subjectAltName", names.map { "DNS:#{_1}" }.join(",")))
    end
    cert.sign(key, OpenSSL::Digest.new("SHA256"))
    cert
  end

  KEY = OpenSSL::PKey::RSA.new(2048)
  OTHER_KEY = OpenSSL::PKey::RSA.new(2048)
  CERT_PEM = certificate(KEY).to_pem
  KEY_PEM = KEY.private_to_pem

  def write_secrets(text, mode: 0o600)
    path = File.join(@dir, "production.env")
    File.write(path, text)
    File.chmod(mode, path)
    path
  end

  def load_pems(cert_value, key_value)
    SecretsFile.load(write_secrets("ORIGIN_CERTIFICATE_PEM=#{cert_value}\nORIGIN_PRIVATE_KEY_PEM=#{key_value}\n"))
  end

  def error_for(&block)
    error = assert_raises(SecretsFile::Error, &block)
    refute_includes error.message, KEY_PEM.lines[1].strip, "a message must not show the key"
    error.message
  end

  def setup
    @dir = Dir.mktmpdir
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def one_line(pem) = pem.strip.gsub("\n", "\\n")
  def spaced(pem) = pem.strip.gsub("\n", " ")

  def test_one_line_with_literal_newlines_quoted
    values = load_pems(%("#{one_line(CERT_PEM)}"), %("#{one_line(KEY_PEM)}"))
    assert_equal CERT_PEM, values["ORIGIN_CERTIFICATE_PEM"]
    assert_equal KEY_PEM, values["ORIGIN_PRIVATE_KEY_PEM"]
  end

  def test_one_line_unquoted_and_double_quoted
    values = load_pems(one_line(CERT_PEM), %(""#{one_line(KEY_PEM)}""))
    assert_equal CERT_PEM, values["ORIGIN_CERTIFICATE_PEM"]
    assert_equal KEY_PEM, values["ORIGIN_PRIVATE_KEY_PEM"]
  end

  def test_line_breaks_turned_into_spaces
    values = load_pems(spaced(CERT_PEM), %("#{spaced(KEY_PEM)}"))
    assert_equal CERT_PEM, values["ORIGIN_CERTIFICATE_PEM"]
    assert_equal KEY_PEM, values["ORIGIN_PRIVATE_KEY_PEM"]
  end

  def test_real_line_breaks_in_quotes
    values = load_pems("'#{CERT_PEM}'", %("#{KEY_PEM}"))
    assert_equal CERT_PEM, values["ORIGIN_CERTIFICATE_PEM"]
    assert_equal KEY_PEM, values["ORIGIN_PRIVATE_KEY_PEM"]
  end

  def test_unquoted_with_real_line_breaks_as_1password_writes_them
    chain = CERT_PEM + self.class.certificate(OTHER_KEY).to_pem
    values = SecretsFile.load(write_secrets(<<~ENV))
      A=1
      ORIGIN_CERTIFICATE_PEM=#{chain.strip}
      ORIGIN_PRIVATE_KEY_PEM=#{KEY_PEM.strip}
      B=2
    ENV
    assert_equal chain, values["ORIGIN_CERTIFICATE_PEM"]
    assert_equal KEY_PEM, values["ORIGIN_PRIVATE_KEY_PEM"]
    assert_equal %w[1 2], values.values_at("A", "B")
  end

  def test_unquoted_pem_without_its_end_line
    text = "ORIGIN_PRIVATE_KEY_PEM=#{KEY_PEM.lines[0..-2].join.strip}\n"
    assert_match(/has no -----END PRIVATE KEY----- line/, error_for { SecretsFile.parse(text) })
  end

  def test_body_without_its_original_wrapping
    body = CERT_PEM.lines[1..-2].join.delete("\n")
    values = load_pems("-----BEGIN CERTIFICATE-----#{body}-----END CERTIFICATE-----", one_line(KEY_PEM))
    assert_equal CERT_PEM, values["ORIGIN_CERTIFICATE_PEM"]
  end

  def test_chain_keeps_every_certificate
    chain = CERT_PEM + self.class.certificate(OTHER_KEY).to_pem
    values = load_pems(one_line(chain), one_line(KEY_PEM))
    assert_equal chain, values["ORIGIN_CERTIFICATE_PEM"]
  end

  def test_mismatched_pair
    message = error_for { load_pems(one_line(CERT_PEM), one_line(OTHER_KEY.private_to_pem)) }
    assert_match(/isn't the key of ORIGIN_CERTIFICATE_PEM/, message)
  end

  def test_first_line_only
    message = error_for { load_pems("-----BEGIN CERTIFICATE-----", one_line(KEY_PEM)) }
    assert_match(/ORIGIN_CERTIFICATE_PEM has no -----END CERTIFICATE----- line/, message)
  end

  def test_unreadable_certificate
    damaged = CERT_PEM.sub(CERT_PEM.lines[3], "A" * 64 + "\n")
    message = error_for { load_pems(one_line(damaged), one_line(KEY_PEM)) }
    assert_match(/ORIGIN_CERTIFICATE_PEM can't be read as a certificate/, message)
  end

  def test_unreadable_key
    damaged = KEY_PEM.sub(KEY_PEM.lines[1], "A" * 64 + "\n")
    message = error_for { load_pems(one_line(CERT_PEM), one_line(damaged)) }
    assert_match(/ORIGIN_PRIVATE_KEY_PEM can't be read as a private key/, message)
  end

  def test_encrypted_key_fails_without_prompting
    encrypted = KEY.private_to_pem(OpenSSL::Cipher.new("aes-256-cbc"), "passphrase")
    message = error_for { load_pems(one_line(CERT_PEM), one_line(encrypted)) }
    assert_match(/encrypted key/, message)

    legacy = KEY.to_pem(OpenSSL::Cipher.new("aes-256-cbc"), "passphrase")
    assert_match(/encrypted key/, error_for { load_pems(one_line(CERT_PEM), one_line(legacy)) })
  end

  def test_public_key_in_place_of_private_key
    message = error_for { load_pems(one_line(CERT_PEM), one_line(KEY.public_to_pem)) }
    assert_match(/holds no PRIVATE KEY block/, message)
  end

  def test_certificate_and_key_swapped
    message = error_for { load_pems(one_line(KEY_PEM), one_line(CERT_PEM)) }
    assert_match(/holds no CERTIFICATE block/, message)
  end

  def test_expired_certificate
    expired = self.class.certificate(KEY, not_after: Time.now - 3600).to_pem
    assert_match(/expired on/, error_for { load_pems(one_line(expired), one_line(KEY_PEM)) })
  end

  def test_only_one_of_the_pair
    path = write_secrets("ORIGIN_CERTIFICATE_PEM=#{one_line(CERT_PEM)}\nORIGIN_PRIVATE_KEY_PEM=\n")
    assert_match(/must both be set/, error_for { SecretsFile.load(path) })
  end

  def test_no_pems_is_fine_for_workers
    values = SecretsFile.load(write_secrets("R2_ACCESS_KEY_ID=abc\n"))
    assert_equal({ "R2_ACCESS_KEY_ID" => "abc" }, values)
  end

  def test_plain_values_are_not_expanded
    values = SecretsFile.parse(<<~ENV)
      # comment
      export A=has spaces and $HOME
      B='single $(whoami)'
      C="double \\"quoted\\""
      D=
    ENV
    assert_equal({ "A" => "has spaces and $HOME", "B" => "single $(whoami)", "C" => 'double "quoted"', "D" => "" }, values)
  end

  def test_unclosed_quote_and_missing_equals
    assert_match(/no closing/, error_for { SecretsFile.parse(%(A="open\nB=1\n)) })
    message = error_for { SecretsFile.parse("A=1\n#{KEY_PEM.lines[1]}") }
    assert_equal "line 2 of the secrets file has no '=' and doesn't continue a value", message
  end

  def test_file_readable_by_others_is_refused
    path = write_secrets("A=1\n", mode: 0o644)
    assert_match(/chmod 600/, error_for { SecretsFile.load(path) })
  end

  def test_default_file_is_in_the_project_root_and_ignored
    root = File.expand_path("../..", __dir__)
    assert_equal File.join(root, ".env.production"), SecretsFile::DEFAULT_PATH
    assert system("git", "-C", root, "check-ignore", "-q", ".env.production"), "git must ignore .env.production"
    assert_includes File.readlines(File.join(root, ".dockerignore"), chomp: true), "**/.env*",
                    "Docker builds use the project root as context and must leave .env files out"
  end

  def deploy_config(text)
    path = File.join(@dir, "deploy.yml")
    File.write(path, text)
    path
  end

  API_CONFIG = <<~YAML.freeze
    service: api
    proxy:
      host: <%= ENV.fetch("TEST_PROXY_HOST", "engine.iglesium.com") %>
      ssl:
        certificate_pem: ORIGIN_CERTIFICATE_PEM
        private_key_pem: ORIGIN_PRIVATE_KEY_PEM
    accessories:
      db:
        host: 10.0.0.1
  YAML

  def test_reads_the_proxy_host_from_the_deploy_config
    assert_equal({ "ORIGIN_CERTIFICATE_PEM" => [ "engine.iglesium.com" ] },
                 SecretsFile.proxy_certificates(deploy_config(API_CONFIG)))
    assert_equal({}, SecretsFile.proxy_certificates(deploy_config("service: worker\n")))
    assert_equal({}, SecretsFile.proxy_certificates(File.join(@dir, "missing.yml")))
  end

  def test_the_real_api_config_names_its_host
    certificates = SecretsFile.proxy_certificates(File.expand_path("../../api/config/deploy.yml", __dir__))
    assert_equal({ "ORIGIN_CERTIFICATE_PEM" => [ "engine.iglesium.com" ] }, certificates)
  end

  def test_wildcard_certificate_covers_the_host
    wildcard = self.class.certificate(KEY, names: [ "*.iglesium.com", "iglesium.com" ]).to_pem
    SecretsFile.check_hosts({ "ORIGIN_CERTIFICATE_PEM" => wildcard }, { "ORIGIN_CERTIFICATE_PEM" => [ "engine.iglesium.com" ] })
  end

  def test_certificate_for_another_host_is_refused
    other = self.class.certificate(KEY, names: [ "*.example.com" ]).to_pem
    message = error_for do
      SecretsFile.check_hosts({ "ORIGIN_CERTIFICATE_PEM" => other }, { "ORIGIN_CERTIFICATE_PEM" => [ "engine.iglesium.com" ] })
    end
    assert_equal "ORIGIN_CERTIFICATE_PEM doesn't cover engine.iglesium.com; it covers *.example.com", message
  end

  def test_wildcard_covers_one_level_only
    wildcard = self.class.certificate(KEY, names: [ "*.iglesium.com" ]).to_pem
    message = error_for do
      SecretsFile.check_hosts({ "ORIGIN_CERTIFICATE_PEM" => wildcard }, { "ORIGIN_CERTIFICATE_PEM" => [ "api.engine.iglesium.com" ] })
    end
    assert_match(/doesn't cover api\.engine\.iglesium\.com/, message)
  end

  def test_proxy_certificate_missing
    message = error_for { SecretsFile.check_hosts({}, { "ORIGIN_CERTIFICATE_PEM" => [ "engine.iglesium.com" ] }) }
    assert_match(/must be set/, message)
  end

  def test_empty_file_as_a_locked_1password_serves_it
    assert_match(/is empty\. If it is the 1Password mount, unlock 1Password/, error_for { SecretsFile.load(write_secrets("")) })
  end

  def test_empty_override_means_the_default
    previous = ENV.fetch("MEDIA_ENGINE_SECRETS", nil)
    ENV["MEDIA_ENGINE_SECRETS"] = ""
    assert_equal SecretsFile::DEFAULT_PATH, SecretsFile.path
  ensure
    ENV["MEDIA_ENGINE_SECRETS"] = previous
  end

  def test_named_pipe_as_1password_mounts_it
    path = File.join(@dir, "pipe.env")
    File.mkfifo(path)
    writer = Thread.new { File.write(path, "ORIGIN_CERTIFICATE_PEM=#{spaced(CERT_PEM)}\nORIGIN_PRIVATE_KEY_PEM=#{one_line(KEY_PEM)}\n") }
    values = SecretsFile.load(path)
    writer.join
    assert_equal CERT_PEM, values["ORIGIN_CERTIFICATE_PEM"]
  end
end
