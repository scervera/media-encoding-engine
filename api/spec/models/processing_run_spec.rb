require "rails_helper"

RSpec.describe ProcessingRun do
  it "builds the run's output prefix from tenant, video and run ids" do
    run = create(:processing_run)
    expect(run.output_prefix("video-engine/"))
      .to eq("video-engine/#{run.tenant.public_id}/#{run.video.public_id}/#{run.public_id}/")
  end
end
