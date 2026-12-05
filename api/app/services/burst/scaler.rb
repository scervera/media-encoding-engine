module Burst
  # Decides how many burst workers should run, from the work they could take:
  # claimable items of the burst stages that need no Mac capability and fit a
  # burst worker's scratch disk.
  #
  # - Scale up only once that work has waited BURST_SCALE_UP_AFTER_MINUTES: the
  #   Mac usually clears short queues on its own, and a container costs money from
  #   the moment it starts.
  # - Aim for one worker per BURST_ITEMS_PER_WORKER waiting items, up to BURST_MAX.
  # - Scale to zero once nothing is waiting and no burst worker holds a lease.
  # - Change at most once per BURST_COOLDOWN_MINUTES, so a start-up is not undone
  #   before the new workers have claimed anything.
  class Scaler
    STAGES = %w[fetch encode assets audio].freeze
    DEFAULTS = {
      "BURST_MAX" => 0, # 0 turns bursting off
      "BURST_SCALE_UP_AFTER_MINUTES" => 5,
      "BURST_ITEMS_PER_WORKER" => 2,
      "BURST_COOLDOWN_MINUTES" => 3,
      # standard-4 has 20 GB of disk; leave room for the image and logs.
      "BURST_SCRATCH_BYTES" => 16_000_000_000
    }.freeze
    # What a burst worker reports (Linux, software encode).
    CAPABILITIES = %w[cores memory_bytes free_disk_bytes total_disk_bytes max_concurrent_encodes os arch agent_version].freeze

    Decision = Data.define(:from, :to, :reason)

    def self.setting(name) = Integer(ENV.fetch(name, DEFAULTS.fetch(name)))

    def initialize(provisioner, now: Time.current)
      @provisioner = provisioner
      @now = now
    end

    def decide
      running = @provisioner.running
      waiting = eligible.count
      oldest = eligible.minimum(Arel.sql("COALESCE(available_at, updated_at)"))
      max = setting("BURST_MAX")

      target =
        if waiting.zero?
          burst_leases.exists? ? running : 0
        elsif @now - oldest >= setting("BURST_SCALE_UP_AFTER_MINUTES").minutes
          [ (waiting.to_f / setting("BURST_ITEMS_PER_WORKER")).ceil, running ].max
        else
          running
        end
      target = target.clamp(0, max)
      Decision.new(running, target, reason(waiting, oldest, running, target))
    end

    # Applies the decision unless it is a no-op or the cooldown is still running.
    def run!
      decision = decide
      return decision if decision.from == decision.to
      return decision if cooling_down? && decision.to.positive?

      error = nil
      begin
        @provisioner.scale_to(decision.to)
      rescue Provisioner::Error => e
        error = e.message
      end
      BurstScaleEvent.create!(provisioner: @provisioner.name, from_count: decision.from, to_count: decision.to,
                              reason: decision.reason, error: error, created_at: @now)
      Rails.logger.public_send(error ? :error : :info,
                               { event: "burst.scale", from: decision.from, to: decision.to,
                                 reason: decision.reason, error: error }.compact.to_json)
      decision
    end

    private

    def setting(name) = self.class.setting(name)

    def eligible
      capable = CAPABILITIES.to_json
      WorkItem.claimable.where(stage: STAGES)
              .where("requires <@ ?::jsonb", capable)
              .where(min_scratch_bytes: ..setting("BURST_SCRATCH_BYTES"))
    end

    def burst_leases
      WorkItem.where(status: "leased", lease_owner_id: Worker.where(kind: "burst").select(:id))
    end

    def cooling_down?
      last = BurstScaleEvent.where(error: nil).maximum(:created_at)
      last && last > @now - setting("BURST_COOLDOWN_MINUTES").minutes
    end

    def reason(waiting, oldest, running, target)
      waited = oldest ? "oldest waited #{((@now - oldest) / 60).round} min" : "nothing waiting"
      "#{waiting} items burst workers can take (#{waited}); #{running} running -> #{target}"
    end
  end
end
