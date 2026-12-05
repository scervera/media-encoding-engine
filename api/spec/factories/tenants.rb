FactoryBot.define do
  factory :tenant do
    sequence(:name) { |n| "tenant-#{n}" }
  end

  factory :video do
    tenant
    source_url { "https://source.example/sermon.mp4?X-Amz-Signature=abc" }
  end

  factory :processing_run do
    video
    tenant { video.tenant }
  end

  factory :work_item do
    run factory: :processing_run
    tenant { run.tenant }
    stage { "encode" }
  end

  factory :webhook_endpoint do
    tenant
    url { "https://app.example/hooks/engine" }
    events { %w[video.ready] }
  end
end
