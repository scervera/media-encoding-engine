require "net/http"

# Minutes viewed, from the data points the edge Worker writes for each delivered segment
# (edge/src/views.ts). For analytics, not billing: busy videos are sampled, and players
# fetch a little more than they show. Cloudflare keeps the data for three months.
class UsageReport
  class Unavailable < StandardError; end

  GROUPS = {
    "day" => "formatDateTime(timestamp, '%Y-%m-%d')",
    "video" => "blob2"
  }.freeze

  def initialize(tenant:, from:, to:, group_by:, video: nil)
    @tenant, @from, @to, @group_by, @video = tenant, from, to, group_by, video
  end

  def rows
    rows = query.map { |row| { @group_by => row["grouped"], "minutes_viewed" => row["minutes"].to_f.round(2) } }
    return rows unless @group_by == "video"

    # The uid is what Stream-compatible clients know a video by.
    uids = @tenant.videos.where(public_id: rows.pluck("video")).pluck(:public_id, :compat_uid).to_h
    rows.map { |row| row.merge("uid" => uids[row["video"]]) }
  end

  # Every value comes from the database or a parsed Date, never from the request's text.
  def sql
    conditions = [ "blob1 = '#{@tenant.public_id}'", "timestamp >= toDateTime('#{@from.iso8601} 00:00:00')",
                   "timestamp < toDateTime('#{(@to + 1).iso8601} 00:00:00')" ]
    conditions << "index1 = '#{@video.public_id}'" if @video
    <<~SQL.squish
      SELECT #{GROUPS.fetch(@group_by)} AS grouped, SUM(_sample_interval * double1) / 60 AS minutes
      FROM #{ENV.fetch("ANALYTICS_DATASET", "media_engine_playback")}
      WHERE #{conditions.join(" AND ")} GROUP BY grouped ORDER BY grouped FORMAT JSON
    SQL
  end

  private

  def query
    account, token = ENV["CLOUDFLARE_ACCOUNT_ID"].presence, ENV["CLOUDFLARE_ANALYTICS_TOKEN"].presence
    raise Unavailable, "not configured" unless account && token

    uri = URI("https://api.cloudflare.com/client/v4/accounts/#{account}/analytics_engine/sql")
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 20) do |http|
      http.post(uri.path, sql, "Authorization" => "Bearer #{token}", "Content-Type" => "text/plain")
    end
    raise Unavailable, "Cloudflare answered #{response.code}" unless response.is_a?(Net::HTTPSuccess)

    JSON.parse(response.body).fetch("data")
  rescue SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, JSON::ParserError => error
    raise Unavailable, error.class.name
  end
end
