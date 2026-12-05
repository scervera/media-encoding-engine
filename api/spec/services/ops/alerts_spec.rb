require "rails_helper"

RSpec.describe Ops::Alerts do
  let(:failure) { Ops::Checks::Failure.new("queue_age", "The queue is stuck.") }

  around { |example| with_env("ALERT_EMAIL" => "ops@example.com") { example.run } }
  before { ActionMailer::Base.deliveries.clear }

  def mails = ActionMailer::Base.deliveries

  it "emails when an alert fires, reminds while it lasts, and says when it recovers" do
    described_class.new.evaluate!([ failure ])
    expect(mails.last.subject).to include("ALERT: queue_age")
    expect(mails.last.to).to eq([ "ops@example.com" ])
    expect(mails.last.body.to_s).to include("The queue is stuck.", "docs/runbooks/operations.md")

    travel 5.minutes
    expect { described_class.new.evaluate!([ failure ]) }.not_to(change { mails.size })

    travel 6.hours
    described_class.new.evaluate!([ failure ])
    expect(mails.last.subject).to include("Still failing: queue_age")

    described_class.new.evaluate!([])
    expect(mails.last.subject).to include("Recovered: queue_age")
    expect(OpsAlert.find_by!(key: "queue_age")).to have_attributes(status: "resolved")
  end

  it "fires again if the problem comes back" do
    described_class.new.evaluate!([ failure ])
    described_class.new.evaluate!([])
    expect { described_class.new.evaluate!([ failure ]) }.to change { mails.size }.by(1)
    expect(mails.last.subject).to include("ALERT")
  end

  it "only logs without ALERT_EMAIL" do
    with_env("ALERT_EMAIL" => nil) { described_class.new.evaluate!([ failure ]) }
    expect(mails).to be_empty
    expect(OpsAlert.firing.pluck(:key)).to eq([ "queue_age" ])
  end
end
