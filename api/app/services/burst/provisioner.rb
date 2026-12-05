module Burst
  # Starts and stops burst workers: extra Linux workers for when the queue
  # backs up (D12c). Each adapter (Cloudflare Containers first; Hetzner could
  # follow) implements #running and #scale_to. Burst workers are ordinary worker
  # agents that claim with a burst worker's token; scaling down sends them
  # SIGTERM, and they hand their items back (Coordinator#release_for_shutdown!).
  class Provisioner
    class Error < StandardError; end

    def self.build
      case ENV.fetch("BURST_PROVISIONER", "none")
      when "none" then nil
      when "cloudflare_containers" then CloudflareContainers.new
      else raise Error, "unknown BURST_PROVISIONER #{ENV['BURST_PROVISIONER'].inspect}"
      end
    end

    def name
      self.class.name.demodulize.underscore
    end

    # How many burst workers are running or starting.
    def running
      raise NotImplementedError
    end

    # Starts or stops workers until `count` are running.
    def scale_to(count)
      raise NotImplementedError
    end

    def scale_up(count = 1) = scale_to(running + count)

    def scale_down(count = 1) = scale_to([ running - count, 0 ].max)
  end
end
