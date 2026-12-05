module V1
  class WebhookEndpointsController < BaseController
    before_action :load_endpoint, except: %i[index create]

    def index
      records, next_cursor = paginate(endpoints)
      render json: { data: records.map { |endpoint| json(endpoint) }, next_cursor: next_cursor }
    end

    # The secret is shown here and after a rotation, never again.
    def create
      endpoint = endpoints.create!(attributes.reverse_merge(events: WebhookEndpoint::EVENTS))
      render json: json(endpoint).merge(secret: endpoint.secret), status: :created
    end

    def update
      @endpoint.update!(attributes)
      render json: json(@endpoint)
    end

    def destroy
      @endpoint.destroy!
      head :no_content
    end

    # The old secret keeps signing for 24 hours.
    def rotate_secret
      @endpoint.rotate_secret!
      render json: json(@endpoint).merge(secret: @endpoint.secret)
    end

    private

    def endpoints
      Current.tenant.webhook_endpoints.where(kind: "native")
    end

    def load_endpoint
      @endpoint = endpoints.find_by!(public_id: params[:id])
    end

    def attributes
      params.permit(:url, :active, events: [])
    end

    def json(endpoint)
      { id: endpoint.public_id, url: endpoint.url, events: endpoint.events, active: endpoint.active,
        previous_secret_expires_at: endpoint.previous_secret_expires_at&.iso8601, created_at: endpoint.created_at.iso8601 }
    end
  end
end
