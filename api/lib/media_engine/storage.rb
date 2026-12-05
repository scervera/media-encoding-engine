require "aws-sdk-s3"

module MediaEngine
  # Output storage: R2 through its S3 API in production, Garage locally and in CI.
  # Every upload sets Content-Type and Cache-Control explicitly (build spec:
  # "Storage layout and playback delivery").
  class Storage
    IMMUTABLE = "public, max-age=31536000, immutable".freeze

    class << self
      def prefix
        ENV.fetch("OUTPUT_PREFIX", "video-engine/")
      end

      def bucket
        ENV.fetch("OUTPUT_BUCKET")
      end

      def default
        @default ||= new
      end

      def reset!
        @default = nil
      end

      # Headers for an output object, by file name. The master playlist is short-lived
      # until the video is ready so later rungs appear; everything else under a run
      # prefix is immutable because each run writes to its own prefix.
      def headers_for(path, ready: false)
        name = File.basename(path)
        case name
        when "master.m3u8"
          { content_type: "application/vnd.apple.mpegurl", cache_control: "public, max-age=#{ready ? 300 : 30}" }
        when /\.m3u8\z/
          { content_type: "application/vnd.apple.mpegurl", cache_control: "public, max-age=300" }
        when /\.(m4s|mp4)\z/
          { content_type: "video/mp4", cache_control: IMMUTABLE }
        when /\.jpe?g\z/
          { content_type: "image/jpeg", cache_control: IMMUTABLE }
        when /\.vtt\z/
          { content_type: "text/vtt", cache_control: IMMUTABLE }
        when /\.m4a\z/
          { content_type: "audio/mp4", cache_control: IMMUTABLE }
        when /\.json\z/
          { content_type: "application/json", cache_control: IMMUTABLE }
        else
          { content_type: "application/octet-stream", cache_control: IMMUTABLE }
        end
      end
    end

    attr_reader :bucket

    # credentials: { access_key_id:, secret_access_key: } for a bucket with its own
    # token (database backups); the output bucket's R2_* variables otherwise.
    def initialize(bucket: self.class.bucket, client: nil, credentials: nil)
      @bucket = bucket
      @client = client
      @credentials = credentials
    end

    def client
      @client ||= Aws::S3::Client.new(**client_options)
    end

    def put(key, body, ready: false, **overrides)
      headers = self.class.headers_for(key, ready: ready).merge(overrides)
      client.put_object(bucket: bucket, key: key, body: body, **headers)
    end

    def exists?(key)
      client.head_object(bucket: bucket, key: key)
      true
    rescue Aws::S3::Errors::NotFound, Aws::S3::Errors::NoSuchKey
      false
    end

    def head(key)
      client.head_object(bucket: bucket, key: key)
    end

    def get(key)
      client.get_object(bucket: bucket, key: key).body.read
    end

    def delete(key)
      client.delete_object(bucket: bucket, key: key)
    end

    def delete_prefix(prefix)
      raise ArgumentError, "refusing to delete #{prefix.inspect}" unless prefix.to_s.end_with?("/") && prefix != self.class.prefix

      client.list_objects_v2(bucket: bucket, prefix: prefix).each do |page|
        keys = page.contents.map { |object| { key: object.key } }
        client.delete_objects(bucket: bucket, delete: { objects: keys, quiet: true }) if keys.any?
      end
    end

    def presigned_get(key, expires_in: 900)
      Aws::S3::Presigner.new(client: client).presigned_url(:get_object, bucket: bucket, key: key, expires_in: expires_in)
    end

    # Liveness of the bucket and credentials, used by /readyz when STORAGE_CHECK=true.
    def reachable?
      client.head_bucket(bucket: bucket)
      true
    rescue StandardError
      false
    end

    private

    def client_options
      options = {
        region: ENV.fetch("S3_REGION", "auto"),
        access_key_id: @credentials ? @credentials.fetch(:access_key_id) : ENV.fetch("R2_ACCESS_KEY_ID"),
        secret_access_key: @credentials ? @credentials.fetch(:secret_access_key) : ENV.fetch("R2_SECRET_ACCESS_KEY"),
        force_path_style: ENV.fetch("S3_FORCE_PATH_STYLE", "false") == "true"
      }
      options[:endpoint] = ENV["S3_ENDPOINT"] if ENV["S3_ENDPOINT"].present?
      # R2 and Garage reject the newer default integrity checksums on some calls.
      options[:request_checksum_calculation] = "when_required"
      options[:response_checksum_validation] = "when_required"
      options
    end
  end
end
