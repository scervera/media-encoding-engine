require "rails_helper"

RSpec.describe StreamCompat::Keys do
  let(:tenant) { create(:tenant) }
  let!(:storage) { stub_storage }
  let(:pair) { OpenSSL::PKey::RSA.new(2048) }
  let(:private_jwk) { described_class.public_jwk(pair).merge("d" => "secret", "kid" => "k1") }

  it "imports a key however Cloudflare handed it out, and keeps only its public half" do
    forms = [ pair.to_pem, pair.public_to_pem, private_jwk.to_json, Base64.strict_encode64(pair.to_pem), Base64.strict_encode64(private_jwk.to_json) ]
    forms.each_with_index do |form, index|
      key = described_class.import(tenant, "key#{index}", "#{form}\n")
      expect(key.public_jwk).to eq(described_class.public_jwk(pair))
    end
    expect(storage).to have_received(:put).with(
      "video-engine/keys/key0.json", { tenant_id: tenant.public_id, jwk: described_class.public_jwk(pair) }.to_json, cache_control: "public, max-age=30"
    )
  end

  it "says nothing about a key it cannot read" do
    [ "private stuff", "{\"kty\": \"EC\"}", "-----BEGIN PRIVATE KEY-----\nprivate stuff" ].each do |text|
      expect { described_class.import(tenant, "k1", text) }.to raise_error(ArgumentError) { |error| expect(error.message).not_to include("private stuff") }
    end
    expect { described_class.import(tenant, "../index/x", pair.to_pem) }.to raise_error(ArgumentError)
  end

  it "imports the same key again without a change, and refuses a clash" do
    first = described_class.import(tenant, "k1", pair.to_pem)
    expect(first).to be_previously_new_record

    again = described_class.import(tenant, "k1", Base64.strict_encode64(pair.to_pem))
    expect(again).to eq(first)
    expect(again).not_to be_previously_new_record
    expect(storage).to have_received(:put).once

    other = OpenSSL::PKey::RSA.new(2048)
    expect { described_class.import(tenant, "k1", other.to_pem) }.to raise_error(ArgumentError, "k1 is already in use with a different key")
    expect { described_class.import(create(:tenant), "k1", pair.to_pem) }.to raise_error(ArgumentError, "k1 is already in use with a different key")

    described_class.revoke(first)
    expect { described_class.import(tenant, "k1", pair.to_pem) }.to raise_error(ArgumentError, "k1 was revoked, and its id cannot be used again")
  end

  it "revokes a key" do
    key, = described_class.generate(tenant)
    described_class.revoke(key)
    expect(storage).to have_received(:delete).with("video-engine/keys/#{key.key_id}.json")
    expect(SigningKey.active).to be_empty
  end
end
