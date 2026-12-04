require "rails_helper"

RSpec.describe MediaEngine::SourceUrl do
  def validate(url, addresses: [ "93.184.216.34" ])
    described_class.validate!(url, resolver: ->(_host) { addresses })
  end

  it "accepts https URLs that resolve to public addresses" do
    expect(validate("https://bucket.example/src.mp4?X-Amz-Signature=abc").host).to eq("bucket.example")
  end

  it "rejects http, credentials, and missing hosts" do
    expect { validate("http://bucket.example/a.mp4") }.to raise_error(described_class::Rejected, /https/)
    expect { validate("https://u:p@bucket.example/a.mp4") }.to raise_error(described_class::Rejected, /credentials/)
    expect { validate("https:///a.mp4") }.to raise_error(described_class::Rejected)
    expect { validate("") }.to raise_error(described_class::Rejected)
  end

  it "rejects hosts resolving to private, loopback, link-local and metadata addresses" do
    %w[10.1.2.3 127.0.0.1 169.254.169.254 172.20.0.5 192.168.1.1 100.64.0.1 0.0.0.0 ::1 fd00::1 fe80::1 ::ffff:10.0.0.1].each do |address|
      expect { validate("https://evil.example/a.mp4", addresses: [ address ]) }
        .to raise_error(described_class::Rejected, /private/), "expected #{address} to be blocked"
    end
  end

  it "rejects when any resolved address is private (no mixing public and private)" do
    expect { validate("https://evil.example/a.mp4", addresses: [ "93.184.216.34", "10.0.0.1" ]) }.to raise_error(described_class::Rejected)
  end

  it "rejects unresolvable hosts" do
    expect { validate("https://nope.example/a.mp4", addresses: []) }.to raise_error(described_class::Rejected, /resolve/)
  end

  it "allows http and private hosts only when ALLOW_INSECURE_SOURCE_URLS=true" do
    ENV["ALLOW_INSECURE_SOURCE_URLS"] = "true"
    expect(validate("http://garage:3900/sources/a.mp4", addresses: [ "172.18.0.2" ]).host).to eq("garage")
  ensure
    ENV.delete("ALLOW_INSECURE_SOURCE_URLS")
  end
end
