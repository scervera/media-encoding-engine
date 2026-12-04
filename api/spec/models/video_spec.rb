require "rails_helper"

RSpec.describe Video do
  let(:video) { create(:video) }

  it "assigns a prefixed public id and a 32-character hex compat uid" do
    expect(video.public_id).to match(/\Avid_[0-9a-z]{16}\z/)
    expect(video.compat_uid).to match(/\A[0-9a-f]{32}\z/)
  end

  it "stores the presigned source URL encrypted" do
    raw = Video.connection.select_value("SELECT source_url FROM videos WHERE id = #{video.id}")
    expect(raw).not_to include("X-Amz-Signature")
    expect(video.reload.source_url).to include("X-Amz-Signature")
  end

  it "follows the spec's status machine" do
    video.transition_to!(:processing)
    video.transition_to!(:playable)
    expect(video.playable_at).to be_present
    video.transition_to!(:ready)
    expect(video.ready_at).to be_present
    video.transition_to!(:processing) # reprocess
    expect(video.status).to eq("processing")
  end

  it "rejects illegal transitions" do
    expect { video.transition_to!(:ready) }.to raise_error(Video::InvalidTransition, "created -> ready")
    video.transition_to!(:deleting)
    video.transition_to!(:deleted)
    expect(video.deleted_at).to be_present
    expect { video.transition_to!(:processing) }.to raise_error(Video::InvalidTransition)
  end

  it "sets playable_at when jumping straight to ready" do
    video.transition_to!(:processing)
    video.transition_to!(:ready)
    expect(video.playable_at).to eq(video.ready_at)
  end

  it "keeps external_ref unique per tenant" do
    create(:video, tenant: video.tenant, external_ref: "sermon_1")
    expect { create(:video, tenant: video.tenant, external_ref: "sermon_1") }.to raise_error(ActiveRecord::RecordNotUnique)
    expect { create(:video, external_ref: "sermon_1") }.not_to raise_error
  end
end
