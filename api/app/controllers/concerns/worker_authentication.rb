# Worker tokens reach only the /internal/v1 worker protocol.
module WorkerAuthentication
  extend ActiveSupport::Concern
  include BearerToken

  included do
    before_action :authenticate_worker!
  end

  private

  def authenticate_worker!
    worker = Worker.authenticate(bearer_token)
    return render_unauthorized unless worker

    Current.worker = worker
    worker.update_column(:last_seen_at, Time.current)
  end
end
