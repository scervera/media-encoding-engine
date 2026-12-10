Rails.application.routes.draw do
  get "/healthz", to: "health#show"
  get "/readyz", to: "health#ready"

  namespace :v1, defaults: { format: :json } do
    get "openapi.json", to: "openapi#show", as: :openapi
    resource :tenant, only: :show
    resources :videos, only: %i[create show index update destroy] do
      member do
        post "reprocess"
        get "playback", to: "playback#show"
        post "playback_tokens", to: "playback#create_token"
        get "artifacts/:kind", to: "playback#artifact", as: :artifact
      end
    end
    resources :webhook_endpoints, only: %i[index create update destroy] do
      post "rotate_secret", on: :member
    end
    get "usage", to: "usage#index"
  end

  # Cloudflare Stream's API. Clients replace https://api.cloudflare.com/client/v4 with /compat.
  scope "compat/accounts/:account_id/stream", module: :stream_compat, defaults: { format: :json } do
    post "copy", to: "videos#copy"
    get ":uid", to: "videos#show"
    delete ":uid", to: "videos#destroy"
    post ":uid/token", to: "videos#token"
    get ":uid/captions", to: "captions#index"
    post ":uid/captions/:language/generate", to: "captions#generate"
    get ":uid/captions/:language/vtt", to: "captions#vtt"
  end

  namespace :internal, defaults: { format: :json } do
    namespace :v1 do
      post "workers/ping", to: "workers#ping"
      post "frames", to: "frames#create"
      post "work_items/claim", to: "work_items#claim"
      post "work_items/:id/heartbeat", to: "work_items#heartbeat", as: :work_item_heartbeat
      post "work_items/:id/complete", to: "work_items#complete", as: :work_item_complete
      post "work_items/:id/fail", to: "work_items#fail", as: :work_item_fail
    end
  end
end
