module ProbeFixtures
  def probe_fixture(name)
    JSON.parse(Rails.root.join("spec/fixtures/probe/#{name}.json").read)
  end

  def media_fixture(name)
    Pipeline::MediaInfo.from_ffprobe(probe_fixture(name))
  end
end

RSpec.configure { |config| config.include ProbeFixtures }
