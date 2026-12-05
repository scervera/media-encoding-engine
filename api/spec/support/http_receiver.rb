require "socket"

# A real HTTP server for one test. Answers each request with the next of `answers` and
# keeps the requests.
class HttpReceiver
  attr_reader :requests

  def initialize(*answers)
    @requests = []
    @server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new do
      answers.each do |answer|
        client = @server.accept
        head = +""
        head << client.gets until head.end_with?("\r\n\r\n")
        body = client.read(head[/content-length: (\d+)/i, 1].to_i)
        @requests << { head: head, body: body }
        client.write(answer)
        client.close
      end
    end
  end

  def url
    "http://127.0.0.1:#{@server.addr[1]}/hook"
  end

  def close
    @thread.kill
    @server.close
  end
end
