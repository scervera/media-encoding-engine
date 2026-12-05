require "net/http"

module Burst
  # Burst workers as Cloudflare Containers (standard-4: 4 vCPU, 12 GiB, 20 GB
  # disk). A small launcher Worker (worker/container/) owns the containers through
  # Durable Objects and exposes:
  #
  #   GET  /instances        -> { "running": n }
  #   POST /scale {count: n} -> { "running": n }
  #
  # authenticated with BURST_LAUNCHER_SECRET. Its lifecycle limits (run time,
  # eviction) are recorded in docs/decisions after the M8 spike.
  class CloudflareContainers < Provisioner
    def initialize(url: ENV.fetch("BURST_LAUNCHER_URL"), secret: ENV.fetch("BURST_LAUNCHER_SECRET"))
      @url = URI(url)
      @secret = secret
    end

    def running
      Integer(request(Net::HTTP::Get.new(path("/instances"))).fetch("running"))
    end

    def scale_to(count)
      post = Net::HTTP::Post.new(path("/scale"), "Content-Type" => "application/json")
      post.body = { count: count }.to_json
      Integer(request(post).fetch("running"))
    end

    private

    def path(suffix)
      File.join(@url.path.presence || "/", suffix)
    end

    def request(req)
      req["Authorization"] = "Bearer #{@secret}"
      response = Net::HTTP.start(@url.host, @url.port, use_ssl: @url.scheme == "https",
                                                       open_timeout: 5, read_timeout: 30) { |http| http.request(req) }
      raise Error, "launcher answered #{response.code}: #{response.body.to_s.truncate(300)}" unless response.is_a?(Net::HTTPSuccess)

      JSON.parse(response.body)
    rescue JSON::ParserError, SocketError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout => e
      raise Error, "launcher unreachable: #{e.message}"
    end
  end
end
