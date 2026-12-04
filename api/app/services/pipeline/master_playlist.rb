module Pipeline
  # Writes the HLS master playlist from the published rung playlists (build spec:
  # "Ladder rules"). Values come from the encoded output, not from the plan.
  module MasterPlaylist
    module_function

    def render(renditions)
      lines = [ "#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS" ]
      renditions.sort_by { |r| [ -r.peak_bandwidth.to_i, -r.height.to_i ] }.each do |rendition|
        attributes = [ "BANDWIDTH=#{rendition.peak_bandwidth.to_i}" ]
        attributes << "AVERAGE-BANDWIDTH=#{rendition.average_bandwidth.to_i}" if rendition.average_bandwidth
        attributes << "RESOLUTION=#{rendition.width}x#{rendition.height}" if rendition.width && rendition.height
        attributes << format("FRAME-RATE=%.3f", rendition.frame_rate) if rendition.frame_rate
        attributes << %(CODECS="#{rendition.codecs}") if rendition.codecs.present?
        lines << "#EXT-X-STREAM-INF:#{attributes.join(",")}"
        lines << "#{rendition.name}/index.m3u8"
      end
      lines.join("\n") + "\n"
    end
  end
end
