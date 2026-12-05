module V1
  # GET /v1/usage?from=&to=&group_by=day|video&video_id=
  class UsageController < BaseController
    def index
      to = date(:to) || Date.current
      from = date(:from) || (to - 29)
      group_by = params.fetch(:group_by, "day")
      api_error!(:unprocessable_content, "invalid_request", "group_by must be day or video") unless UsageReport::GROUPS.key?(group_by)
      api_error!(:unprocessable_content, "invalid_request", "from is after to") if from > to

      video = Current.tenant.videos.find_by!(public_id: params[:video_id]) if params[:video_id].present?
      report = UsageReport.new(tenant: Current.tenant, from: from, to: to, group_by: group_by, video: video)
      render json: { from: from.iso8601, to: to.iso8601, data: report.rows }
    rescue UsageReport::Unavailable => error
      Rails.logger.warn({ event: "usage.unavailable", message: error.message }.to_json)
      render_error(:service_unavailable, "usage_unavailable", "Viewing analytics are not available")
    end

    private

    def date(name)
      Date.iso8601(params[name]) if params[name].present?
    rescue Date::Error
      api_error!(:unprocessable_content, "invalid_request", "#{name} must be a date such as 2026-12-04")
    end
  end
end
