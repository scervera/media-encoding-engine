module Playback
  # The URLs a player needs. For a signed video they carry a token, which sits in the path
  # so that the relative URLs inside playlists keep it.
  class Links
    attr_reader :token, :expires_at

    def initialize(video, ttl: Token::DEFAULT_TTL, signed: video.visibility == "signed")
      @video = video
      @run = Index.run_for(video)
      return unless signed && @run

      @expires_at = ttl.from_now
      @token = Token.mint(video, @run, @expires_at)
    end

    def playable?
      @run.present?
    end

    def as_json(*)
      kinds = @run.artifacts.pluck(:kind)
      {
        hls: url("hls/master.m3u8"),
        poster: (url("poster.jpg") if kinds.include?("poster")),
        sprite: (url("thumbs/sprite.vtt") if kinds.include?("sprite_vtt")),
        # Add ?time=12s&height=720 for any other frame.
        thumbnail: (url("thumbnail.jpg") if @video.kind == "video"),
        expires_at: expires_at&.utc&.iso8601
      }
    end

    private

    def url(file)
      path = [ @video.tenant.public_id, @video.public_id, @run.public_id, file ]
      path.unshift("t", token) if token
      [ ENV.fetch("PLAYBACK_BASE_URL", "https://media.iglesium.com").chomp("/"), *path ].join("/")
    end
  end
end
