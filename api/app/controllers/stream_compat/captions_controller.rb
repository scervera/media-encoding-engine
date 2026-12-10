module StreamCompat
  # Stream's generated captions (StreamCompat::Captions). Uploaded caption files are not
  # supported.
  class CaptionsController < BaseController
    # GET /compat/accounts/:account_id/stream/:uid/captions
    def index
      render_result(captions.list)
    end

    # POST /compat/accounts/:account_id/stream/:uid/captions/:language/generate
    def generate
      render_result(captions.generate(params[:language]))
    rescue Captions::Refused => error
      render_error(:bad_request, "invalid_request", error.message)
    end

    # GET /compat/accounts/:account_id/stream/:uid/captions/:language/vtt: the file itself,
    # not Stream's envelope.
    def vtt
      body = captions.vtt(params[:language])
      return render_error(:not_found, "not_found", "No captions are ready in this language") unless body

      render plain: body, content_type: "text/vtt"
    end

    private

    def captions
      @captions ||= Captions.new(
        Current.tenant.videos.where.not(status: %w[deleting deleted]).find_by!(compat_uid: params[:uid])
      )
    end
  end
end
