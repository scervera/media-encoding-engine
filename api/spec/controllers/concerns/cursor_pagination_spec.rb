require "rails_helper"

RSpec.describe CursorPagination, type: :controller do
  controller(V1::BaseController) do
    def index
      records, next_cursor = paginate(Current.tenant.videos)
      render json: { data: records.map(&:public_id), next_cursor: next_cursor }
    end
  end

  let(:tenant) { create(:tenant) }
  let!(:videos) { create_list(:video, 5, tenant: tenant) }

  before { request.headers["Authorization"] = bearer(issue_api_key(tenant: tenant).last) }

  it "walks every record newest first, without repeats" do
    seen = []
    cursor = nil
    loop do
      get :index, params: { limit: 2, cursor: cursor }.compact
      body = JSON.parse(response.body)
      seen.concat(body["data"])
      cursor = body["next_cursor"]
      break unless cursor
    end
    expect(seen).to eq(videos.reverse.map(&:public_id))
  end

  it "rejects a malformed cursor" do
    get :index, params: { cursor: "not-a-cursor" }
    expect(response).to have_http_status(:unprocessable_content)
  end
end
