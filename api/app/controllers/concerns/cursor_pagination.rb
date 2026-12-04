# Cursor pagination for list endpoints: newest first, opaque cursor, limit 1-100.
module CursorPagination
  DEFAULT_LIMIT = 25
  MAX_LIMIT = 100

  private

  def paginate(scope)
    limit = params.fetch(:limit, DEFAULT_LIMIT).to_i.clamp(1, MAX_LIMIT)
    scope = scope.reorder(id: :desc)
    scope = scope.where("#{scope.table_name}.id < ?", decode_cursor(params[:cursor])) if params[:cursor].present?
    records = scope.limit(limit + 1).to_a
    next_cursor = records.size > limit ? encode_cursor(records[limit - 1].id) : nil
    [ records.first(limit), next_cursor ]
  end

  def encode_cursor(id)
    Base64.urlsafe_encode64({ id: id }.to_json, padding: false)
  end

  def decode_cursor(cursor)
    Integer(JSON.parse(Base64.urlsafe_decode64(cursor)).fetch("id"))
  rescue ArgumentError, JSON::ParserError, KeyError, TypeError
    api_error!(:unprocessable_content, "invalid_request", "Invalid cursor")
  end
end
