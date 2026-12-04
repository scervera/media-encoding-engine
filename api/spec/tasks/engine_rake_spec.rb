require "rails_helper"
require "rake"

RSpec.describe "engine rake tasks" do
  before(:all) do
    Rails.application.load_tasks if Rake::Task.tasks.none? { |task| task.name.start_with?("engine:") }
  end

  def run_task(name, env = {})
    original = ENV.to_h
    env.each { |key, value| ENV[key] = value }
    task = Rake::Task[name]
    task.reenable
    output = StringIO.new
    $stdout = output
    task.invoke
    output.string
  ensure
    $stdout = STDOUT
    ENV.replace(original)
  end

  it "creates a tenant, then an API key that is printed once and authenticates" do
    run_task("engine:tenant:create", "NAME" => "iglesium")
    output = run_task("engine:api_key:create", "TENANT" => "iglesium", "LABEL" => "iglesium-prod", "SCOPES" => "native,compat")
    token = output.lines.last.strip
    key = ApiKey.authenticate(token)
    expect(key.label).to eq("iglesium-prod")
    expect(key.scopes).to eq(%w[native compat])

    run_task("engine:api_key:revoke", "PREFIX" => key.prefix)
    expect(ApiKey.authenticate(token)).to be_nil
  end

  it "creates a worker and prints its token" do
    output = run_task("engine:worker:create", "NAME" => "mac-studio", "KIND" => "mac")
    expect(Worker.authenticate(output.lines.last.strip)&.name).to eq("mac-studio")
  end

  it "seeds the bootstrap tenant without printing secrets" do
    ENV["BOOTSTRAP_TENANT_NAME"] = "iglesium"
    expect { load Rails.root.join("db/seeds.rb") }.to output(/Bootstrap tenant: iglesium/).to_stdout
    expect { load Rails.root.join("db/seeds.rb") }.not_to change(Tenant, :count)
  ensure
    ENV.delete("BOOTSTRAP_TENANT_NAME")
  end
end
