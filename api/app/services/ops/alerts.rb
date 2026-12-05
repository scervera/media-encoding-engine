module Ops
  # Turns failing checks into alert rows and emails: one when a check starts
  # failing, a reminder every ALERT_REPEAT_HOURS while it lasts, and one when it
  # recovers. Without ALERT_EMAIL the alerts are only logged.
  class Alerts
    def self.recipient
      ENV["ALERT_EMAIL"].presence
    end

    def initialize(now: Time.current)
      @now = now
      @repeat = Checks.setting("ALERT_REPEAT_HOURS").hours
    end

    def evaluate!(failures)
      failing = failures.index_by(&:key)
      changes = { fired: [], reminded: [], resolved: [] }

      failing.each_value do |failure|
        alert = OpsAlert.find_or_initialize_by(key: failure.key)
        if alert.new_record? || alert.status == "resolved"
          alert.assign_attributes(status: "firing", fired_at: @now, resolved_at: nil, notified_at: nil)
          changes[:fired] << alert
        elsif alert.notified_at.nil? || alert.notified_at <= @now - @repeat
          changes[:reminded] << alert
        end
        alert.summary = failure.summary
        alert.save!
      end
      OpsAlert.firing.where.not(key: failing.keys).find_each do |alert|
        alert.update!(status: "resolved", resolved_at: @now)
        changes[:resolved] << alert
      end

      notify(changes)
      changes
    end

    private

    def notify(changes)
      return if changes.values.all?(&:empty?)

      Rails.logger.warn({ event: "ops.alerts", **changes.transform_values { |alerts| alerts.map(&:key) } }.to_json)
      return unless self.class.recipient

      OpsAlertMailer.with(changes.transform_values { |alerts| alerts.map(&:id) }).summary.deliver_now
      (changes[:fired] + changes[:reminded]).each { |alert| alert.update!(notified_at: @now) }
    end
  end
end
