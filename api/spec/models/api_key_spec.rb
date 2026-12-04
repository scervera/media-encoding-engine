require "rails_helper"

RSpec.describe ApiKey do
  let(:tenant) { create(:tenant) }

  it "stores only a digest and authenticates the token shown once" do
    key, token = ApiKey.issue!(tenant: tenant, label: "prod", scopes: %w[native compat])
    expect(token).to start_with("mek_#{key.prefix}_")
    expect(key.key_digest).not_to include(token)
    expect(ApiKey.authenticate(token)).to eq(key)
  end

  it "rejects wrong, malformed and revoked tokens" do
    key, token = ApiKey.issue!(tenant: tenant, label: "prod", scopes: %w[native])
    expect(ApiKey.authenticate("#{token}x")).to be_nil
    expect(ApiKey.authenticate("garbage")).to be_nil
    expect(ApiKey.authenticate(nil)).to be_nil
    key.revoke!
    expect(ApiKey.authenticate(token)).to be_nil
  end

  it "does not accept worker tokens" do
    _worker, worker_token = Worker.issue!(name: "w1", kind: "linux")
    expect(ApiKey.authenticate(worker_token)).to be_nil
  end

  it "validates scopes" do
    expect { ApiKey.issue!(tenant: tenant, label: "x", scopes: %w[admin]) }.to raise_error(ActiveRecord::RecordInvalid, /unknown: admin/)
    expect { ApiKey.issue!(tenant: tenant, label: "x", scopes: []) }.to raise_error(ActiveRecord::RecordInvalid)
  end
end
