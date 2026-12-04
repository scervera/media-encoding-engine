require "rails_helper"

RSpec.describe MediaEngine::Redaction do
  it "strips query strings from URL params, at any depth" do
    params = { "source_url" => "https://b/src.mp4?X-Amz-Signature=s", "video" => { "url" => "https://x/y?t=1" }, "title" => "a?b" }
    expect(described_class.redact_params(params)).to eq(
      "source_url" => "https://b/src.mp4?[REDACTED]", "video" => { "url" => "https://x/y?[REDACTED]" }, "title" => "a?b"
    )
  end
end
