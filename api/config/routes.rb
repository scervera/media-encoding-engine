Rails.application.routes.draw do
  get "/healthz", to: "health#show"
  get "/readyz", to: "health#ready"

  namespace :v1, defaults: { format: :json } do
    get "openapi.json", to: "openapi#show", as: :openapi
    resource :tenant, only: :show
  end

  namespace :internal, defaults: { format: :json } do
    namespace :v1 do
      post "workers/ping", to: "workers#ping"
    end
  end
end
