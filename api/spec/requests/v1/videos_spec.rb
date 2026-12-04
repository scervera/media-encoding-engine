require "swagger_helper"

RSpec.describe "V1 videos", type: :request do
  let(:tenant) { create(:tenant, name: "iglesium") }
  let(:Authorization) { bearer(issue_api_key(tenant: tenant).last) }

  before { stub_public_dns }

  video_schema = {
    type: :object,
    required: %w[id status created_at],
    properties: {
      id: { type: :string, example: "vid_9f3k2abc0d1e2f3g" },
      status: { type: :string, enum: Video::STATUSES },
      kind: { type: :string, enum: Video::KINDS },
      external_ref: { type: :string, nullable: true },
      visibility: { type: :string, enum: Video::VISIBILITIES },
      metadata: { type: :object },
      duration_seconds: { type: :number, nullable: true },
      width: { type: :integer, nullable: true },
      height: { type: :integer, nullable: true },
      has_audio: { type: :boolean, nullable: true },
      created_at: { type: :string, format: "date-time" },
      playable_at: { type: :string, format: "date-time", nullable: true },
      ready_at: { type: :string, format: "date-time", nullable: true },
      error: { type: :object, nullable: true, properties: { code: { type: :string } } },
      media: { type: :object, nullable: true },
      run: { type: :object, nullable: true, description: "Current processing run with its stage timeline" },
      renditions: { type: :array, items: { type: :object } }
    }
  }

  path "/v1/videos" do
    post "Create a video and start processing" do
      tags "Videos"
      security [ api_key: [] ]
      consumes "application/json"
      produces "application/json"
      parameter name: "Idempotency-Key", in: :header, type: :string, required: false
      parameter name: :body, in: :body, schema: {
        type: :object,
        required: %w[source_url],
        properties: {
          source_url: { type: :string, description: "Presigned GET URL, valid for at least 24 hours" },
          external_ref: { type: :string },
          visibility: { type: :string, enum: Video::VISIBILITIES },
          metadata: { type: :object },
          features: {
            type: :object,
            properties: {
              ladder: { type: :object, properties: { max_height: { type: :integer, enum: [ 360, 480, 720, 1080 ] },
                                                     first_rung: { type: :integer, enum: [ 360, 480, 720, 1080 ] } } },
              thumbnails: { type: :boolean },
              audio_artifact: { type: :boolean },
              transcript: { type: :object, properties: { language: { type: :string }, prompt: { type: :string },
                                                         word_timestamps: { type: :boolean } } }
            }
          }
        }
      }
      let(:body) do
        { source_url: "https://app-bucket.example/src/sermon.mp4?X-Amz-Signature=abc", external_ref: "sermon_8841",
          metadata: { title: "Sunday Service" }, features: { ladder: { max_height: 720, first_rung: 360 } } }
      end

      response "202", "accepted; processing started" do
        schema video_schema
        run_test! do |response|
          json = JSON.parse(response.body)
          video = Video.find_by!(public_id: json["id"])
          expect(json).to include("status" => "processing", "external_ref" => "sermon_8841", "visibility" => "public")
          expect(video.current_run.work_items.pluck(:stage)).to eq(%w[fetch])
          expect(video.current_run.features["ladder"]).to eq("max_height" => 720, "first_rung" => 360)
          expect(json.to_s).not_to include("X-Amz-Signature")
        end
      end

      response "200", "an existing video with the same external_ref" do
        before { Videos::Create.call(tenant: tenant, params: { source_url: "https://app-bucket.example/a.mp4", external_ref: "sermon_8841" }) }
        schema video_schema
        run_test! { expect(Video.where(external_ref: "sermon_8841").count).to eq(1) }
      end

      response "422", "rejected source URL" do
        let(:body) { { source_url: "http://169.254.169.254/latest/meta-data" } }
        schema "$ref" => "#/components/schemas/error"
        run_test! { |response| expect(JSON.parse(response.body).dig("error", "code")).to eq("invalid_source_url") }
      end

      response "422", "invalid features" do
        let(:body) { { source_url: "https://app-bucket.example/a.mp4", features: { ladder: { max_height: 999 } } } }
        schema "$ref" => "#/components/schemas/error"
        run_test!
      end
    end

    get "List videos" do
      tags "Videos"
      security [ api_key: [] ]
      produces "application/json"
      parameter name: :external_ref, in: :query, type: :string, required: false
      parameter name: :status, in: :query, type: :string, required: false
      parameter name: :cursor, in: :query, type: :string, required: false
      parameter name: :limit, in: :query, type: :integer, required: false

      response "200", "videos, newest first" do
        before do
          2.times { |n| Videos::Create.call(tenant: tenant, params: { source_url: "https://b.example/#{n}.mp4", external_ref: "ref_#{n}" }) }
          Videos::Create.call(tenant: create(:tenant), params: { source_url: "https://b.example/x.mp4" })
        end
        let(:external_ref) { "ref_1" }
        schema type: :object, required: %w[data next_cursor], properties: {
          data: { type: :array, items: video_schema }, next_cursor: { type: :string, nullable: true }
        }
        run_test! do |response|
          json = JSON.parse(response.body)
          expect(json["data"].map { |v| v["external_ref"] }).to eq(%w[ref_1])
        end
      end
    end
  end

  path "/v1/videos/{id}" do
    parameter name: :id, in: :path, type: :string
    let(:video) { Videos::Create.call(tenant: tenant, params: { source_url: "https://b.example/a.mp4" }).video }
    let(:id) { video.public_id }

    get "Status, stage progress, media info and renditions" do
      tags "Videos"
      security [ api_key: [] ]
      produces "application/json"

      response "200", "the video" do
        schema video_schema
        run_test! { |response| expect(JSON.parse(response.body).dig("run", "stages").map { |s| s["stage"] }).to eq(%w[fetch]) }
      end

      response "404", "not found, or another tenant's video" do
        let(:id) { Videos::Create.call(tenant: create(:tenant), params: { source_url: "https://b.example/a.mp4" }).video.public_id }
        schema "$ref" => "#/components/schemas/error"
        run_test!
      end
    end

    patch "Replace an expired source_url, or update metadata or visibility" do
      tags "Videos"
      security [ api_key: [] ]
      consumes "application/json"
      produces "application/json"
      parameter name: :body, in: :body, schema: {
        type: :object,
        properties: { source_url: { type: :string }, metadata: { type: :object }, visibility: { type: :string, enum: Video::VISIBILITIES } }
      }

      response "200", "updated; a run that failed with source_expired resumes" do
        before do
          video
          worker = Worker.issue!(name: "w1", kind: "linux").first
          item = Pipeline::Coordinator.claim(worker, [])
          Pipeline::Coordinator.fail!(item, item.lease_token, error_code: "source_expired", retryable: false)
        end
        let(:body) { { source_url: "https://b.example/fresh.mp4?sig=new", metadata: { title: "New" } } }
        schema video_schema
        run_test! do |response|
          json = JSON.parse(response.body)
          expect(json).to include("status" => "processing", "metadata" => { "title" => "New" })
          expect(video.reload.source_url).to end_with("sig=new")
        end
      end

      response "422", "invalid visibility" do
        let(:body) { { visibility: "secret" } }
        schema "$ref" => "#/components/schemas/error"
        run_test!
      end
    end
  end
end
