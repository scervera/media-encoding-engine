# One email per check run that changed something: new alerts, reminders for
# alerts still firing, and recoveries.
class OpsAlertMailer < ApplicationMailer
  def summary
    @fired = OpsAlert.where(id: params[:fired]).order(:key)
    @reminded = OpsAlert.where(id: params[:reminded]).order(:key)
    @resolved = OpsAlert.where(id: params[:resolved]).order(:key)
    @still_firing = OpsAlert.firing.where.not(id: @fired.ids + @reminded.ids).order(:key)
    mail(to: Ops::Alerts.recipient, subject: subject_line)
  end

  private

  def subject_line
    host = ENV.fetch("ENGINE_HOST", "media engine")
    if @fired.any?
      "[#{host}] ALERT: #{@fired.map(&:key).join(', ')}"
    elsif @reminded.any?
      "[#{host}] Still failing: #{@reminded.map(&:key).join(', ')}"
    else
      "[#{host}] Recovered: #{@resolved.map(&:key).join(', ')}"
    end
  end
end
