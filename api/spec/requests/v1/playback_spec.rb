require "swagger_helper"

RSpec.describe "Playback", type: :request do
  let(:key) { issue_api_key }
  let(:tenant) { key.first.tenant }
  let(:Authorization) { bearer(key.last) }
  let(:visibility) { "public" }
  let(:video) { start_video(tenant: tenant, visibility: visibility, duration_seconds: 60, height: 720) }
  let(:run) { video.current_run }
  let(:id) { video.public_id }
  let(:base) { "#{tenant.public_id}/#{video.public_id}/#{run.public_id}" }

  before do
    stub_public_dns
    run.update!(first_playable_at: Time.current)
    run.artifacts.create!(tenant: tenant, video: video, kind: "poster", path: "poster.jpg", content_type: "image/jpeg")
    run.artifacts.create!(tenant: tenant, video: video, kind: "transcript_vtt", path: "transcript/transcript.vtt", content_type: "text/vtt", bytes: 9)
  end

  links = {
    hls: { type: :string }, poster: { type: :string, nullable: true }, sprite: { type: :string, nullable: true },
    thumbnail: { type: :string, nullable: true, description: "Takes ?time=12s&height=720 for any frame" },
    expires_at: { type: :string, format: "date-time", nullable: true, description: "Null for public videos" }
  }

  path "/v1/videos/{id}/playback" do
    parameter name: :id, in: :path, type: :string
    get "Playback URLs; for a signed video they carry a 6-hour token" do
      tags "Playback"
      security [ api_key: [] ]
      produces "application/json"

      response "200", "a public video" do
        schema type: :object, required: %w[hls], properties: links
        run_test! do |response|
          expect(JSON.parse(response.body)).to eq(
            "hls" => "https://media.test/#{base}/hls/master.m3u8", "poster" => "https://media.test/#{base}/poster.jpg",
            "sprite" => nil, "thumbnail" => "https://media.test/#{base}/thumbnail.jpg", "expires_at" => nil
          )
        end
      end

      response "200", "a signed video" do
        let(:visibility) { "signed" }
        schema type: :object, required: %w[hls], properties: links
        run_test! do |response|
          json = JSON.parse(response.body)
          expect(json["hls"]).to match(%r{\Ahttps://media.test/t/\d+\.[\w-]{43}/#{base}/hls/master.m3u8\z})
          expect(Time.iso8601(json["expires_at"])).to be_within(5.seconds).of(6.hours.from_now)
        end
      end

      response "409", "nothing is playable yet" do
        before { run.update!(first_playable_at: nil) }
        schema "$ref" => "#/components/schemas/error"
        run_test!
      end
    end
  end

  path "/v1/videos/{id}/playback_tokens" do
    parameter name: :id, in: :path, type: :string
    post "Mint a playback token with its own lifetime" do
      tags "Playback"
      security [ api_key: [] ]
      consumes "application/json"
      produces "application/json"
      parameter name: :body, in: :body, schema: {
        type: :object, properties: { ttl_seconds: { type: :integer, minimum: 60, maximum: 86_400, default: 21_600 } }
      }
      let(:body) { { ttl_seconds: 600 } }

      response "201", "the token, and URLs that carry it" do
        schema type: :object, required: %w[token hls expires_at], properties: links.merge(token: { type: :string })
        run_test! do |response|
          json = JSON.parse(response.body)
          expect(json["hls"]).to include("/t/#{json["token"]}/")
          expect(Time.iso8601(json["expires_at"])).to be_within(5.seconds).of(10.minutes.from_now)
        end
      end

      response "422", "lifetime out of range" do
        let(:body) { { ttl_seconds: 10 } }
        schema "$ref" => "#/components/schemas/error"
        run_test!
      end
    end
  end

  path "/v1/videos/{id}/artifacts/{kind}" do
    parameter name: :id, in: :path, type: :string
    parameter name: :kind, in: :path, type: :string, enum: V1::PlaybackController::ARTIFACT_KINDS
    get "A 15-minute download link for the audio file or the transcript" do
      tags "Playback"
      security [ api_key: [] ]
      produces "application/json"
      let(:kind) { "transcript_vtt" }

      response "200", "the link" do
        before { allow(stub_storage).to receive(:presigned_get).with("#{run.output_prefix}transcript/transcript.vtt", expires_in: 900).and_return("https://r2/x") }
        schema type: :object, required: %w[url expires_at], properties: {
          kind: { type: :string }, content_type: { type: :string }, bytes: { type: :integer, nullable: true },
          url: { type: :string }, expires_at: { type: :string, format: "date-time" }
        }
        run_test! { |response| expect(JSON.parse(response.body)["url"]).to eq("https://r2/x") }
      end

      response "404", "no such file, or not one to download" do
        let(:kind) { "audio" }
        schema "$ref" => "#/components/schemas/error"
        run_test!
      end
    end
  end

  path "/v1/usage" do
    get "Minutes viewed, for analytics (not billing)" do
      tags "Usage"
      security [ api_key: [] ]
      produces "application/json"
      parameter name: :from, in: :query, type: :string, format: :date, required: false, description: "Default: 30 days up to 'to'"
      parameter name: :to, in: :query, type: :string, format: :date, required: false, description: "Inclusive. Default: today (UTC)"
      parameter name: :group_by, in: :query, type: :string, enum: UsageReport::GROUPS.keys, required: false
      parameter name: :video_id, in: :query, type: :string, required: false
      let(:from) { "2026-12-01" }
      let(:to) { "2026-12-02" }
      let(:video_id) { video.public_id }

      response "200", "totals" do
        before do
          stub_const("ENV", ENV.to_h.merge("CLOUDFLARE_ACCOUNT_ID" => "acc", "CLOUDFLARE_ANALYTICS_TOKEN" => "tok"))
          answer = Net::HTTPOK.new("1.1", "200", "OK")
          allow(answer).to receive(:body).and_return({ data: [ { grouped: "2026-12-01", minutes: 12.345 } ] }.to_json)
          http = instance_double(Net::HTTP)
          allow(Net::HTTP).to receive(:start).and_yield(http)
          allow(http).to receive(:post) { |_path, sql, _headers| @sql = sql; answer }
        end
        schema type: :object, required: %w[from to data], properties: {
          from: { type: :string }, to: { type: :string }, data: { type: :array, items: { type: :object } }
        }
        run_test! do |response|
          expect(JSON.parse(response.body)["data"]).to eq([ { "day" => "2026-12-01", "minutes_viewed" => 12.35 } ])
          expect(@sql).to include("blob1 = '#{tenant.public_id}'", "index1 = '#{video.public_id}'",
                                  "timestamp < toDateTime('2026-12-03 00:00:00')", "SUM(_sample_interval * double1) / 60")
        end
      end

      it "gives each video's uid" do
        report = UsageReport.new(tenant: tenant, from: Date.current, to: Date.current, group_by: "video")
        allow(report).to receive(:query).and_return([ { "grouped" => id, "minutes" => "3" }, { "grouped" => "vid_gone", "minutes" => 1 } ])
        expect(report.rows).to eq([ { "video" => id, "minutes_viewed" => 3.0, "uid" => video.compat_uid },
                                    { "video" => "vid_gone", "minutes_viewed" => 1.0, "uid" => nil } ])
      end

      response "503", "analytics are not set up" do
        schema "$ref" => "#/components/schemas/error"
        run_test!
      end

      response "422", "not a date" do
        let(:from) { "'; DROP" }
        schema "$ref" => "#/components/schemas/error"
        run_test!
      end
    end
  end

  it "does not show another tenant's video" do
    get "/v1/videos/#{start_video.public_id}/playback", headers: { "Authorization" => bearer(key.last) }
    expect(response).to have_http_status(:not_found)
  end

  describe "changing visibility" do
    def make_signed
      patch "/v1/videos/#{id}", params: { visibility: "signed" }, headers: { "Authorization" => bearer(key.last) }, as: :json
    end

    it "tells the edge" do
      storage = stub_storage
      make_signed
      expect(storage).to have_received(:put).with(%r{index/#{id}}, /"visibility":"signed"/, anything)
    end

    it "does not happen when the edge cannot be told" do
      allow(stub_storage).to receive(:put).and_raise(Aws::S3::Errors::ServiceError.new(nil, "down"))
      expect { make_signed }.to raise_error(Aws::S3::Errors::ServiceError)
      expect(video.reload.visibility).to eq("public")
    end
  end

  describe "frames on demand" do
    before do
      run.renditions.create!(tenant: tenant, video: video, name: "360p", height: 360, width: 640, playlist_path: "hls/360p/index.m3u8", published_at: Time.current)
      run.renditions.create!(tenant: tenant, video: video, name: "720p", height: 720, width: 1280, playlist_path: "hls/720p/index.m3u8", published_at: Time.current)
      stub_const("Playback::Frames::WAIT", 0.seconds)
    end

    def ask(secret: "edge-secret", **body)
      post "/internal/v1/frames", params: { run_id: run.public_id, time: 12, height: 360 }.merge(body),
                                  headers: { "Authorization" => bearer(secret) }, as: :json
      response.status
    end

    it "queues a frame once, ahead of everything, and answers when it is there" do
      expect([ ask, ask ]).to eq([ 504, 504 ])
      item = run.work_items.find_by!(stage: "frame")
      expect(item).to have_attributes(rung: "t12_h360", priority: 1)
      expect(item.payload).to include("playlist_path" => "hls/360p/index.m3u8", "path" => "frames/t12_h360.jpg")
      item.update!(status: "completed")
      expect(ask).to eq(200)
      expect(VideoPresenter.new(video).as_json[:run][:stages].map { |s| s[:stage] }).not_to include("frame")
    end

    it "refuses frames that do not exist, too many of them, and other callers" do
      expect(ask(time: 61)).to eq(422)
      expect(ask(height: 361)).to eq(422)
      expect(ask(height: 1080)).to eq(422)
      expect(ask(secret: "guess")).to eq(401)
      expect(ask(secret: "")).to eq(401)
      stub_const("Playback::Frames::MAX_PER_RUN", 0)
      expect(ask).to eq(429)
    end
  end
end
