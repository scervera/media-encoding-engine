module StreamCompat
  class VideosController < BaseController
    MAX_TOKEN_TTL = 24.hours
    DEFAULT_TOKEN_TTL = 1.hour

    # POST /compat/accounts/:account_id/stream/copy
    def copy
      meta = params[:meta].respond_to?(:to_unsafe_h) ? params[:meta].to_unsafe_h : {}
      meta["name"] ||= params[:name] if params[:name].present?
      result = Videos::Create.call(tenant: Current.tenant, params: {
        source_url: (params[:input].presence || params[:url]).to_s, metadata: meta,
        visibility: ActiveModel::Type::Boolean.new.cast(params[:requireSignedURLs]) ? "signed" : "public",
        features: copy_features
      }.compact)
      render_result(VideoObject.new(result.video))
    end

    # GET /compat/accounts/:account_id/stream/:uid
    def show
      render_result(VideoObject.new(find_video))
    end

    # DELETE /compat/accounts/:account_id/stream/:uid
    def destroy
      Videos::Delete.call(find_video)
      render_result(nil)
    end

    # POST /compat/accounts/:account_id/stream/:uid/token
    def token
      video = find_video
      expires = params[:exp].present? ? Time.at(params[:exp].to_i) : DEFAULT_TOKEN_TTL.from_now
      unless expires.between?(Time.current, (MAX_TOKEN_TTL + 1.minute).from_now)
        api_error!(:bad_request, "invalid_request", "exp must be in the next 24 hours")
      end
      if params[:accessRules].present? || params[:pem].present?
        api_error!(:bad_request, "invalid_request", "accessRules and pem are not supported")
      end
      render_result({ token: Playback::Token.mint_jwt(video, expires, not_before: params[:nbf].presence&.to_i) })
    end

    private

    # Captions need the source, which the worker keeps for a few hours only: a tenant with
    # compat_captions set (auto or a language) has every copy transcribed while it is there.
    def copy_features
      language = Current.tenant.effective_config["compat_captions"].presence
      { "transcript" => { "language" => language } } if language
    end

    def find_video
      Current.tenant.videos.where.not(status: %w[deleting deleted]).find_by!(compat_uid: params[:uid])
    end
  end
end
