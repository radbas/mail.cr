require "socket"

# A scripted fake server for protocol specs. It runs on one end of a `UNIXSocket.pair`;
# the client gets a `Transport::Connection` on the other end.
#
# ```
# server = FakeServer.new
# server.script do |fake|
#   fake.send "* OK ready"
#   fake.expect "a1 NOOP"
#   fake.send "a1 OK done"
# end
# client = SomeClient.new(server.connection)
# ...
# server.finish # re-raises any expectation failure from the server fiber
# ```
class FakeServer
  getter connection : Radbas::Mail::Transport::Connection

  @server : UNIXSocket
  @done = Channel(Exception?).new(1)

  def initialize
    @server, client = UNIXSocket.pair
    @server.read_timeout = 5.seconds
    @connection = Radbas::Mail::Transport::Connection.new(client)
  end

  # Runs the script in its own fiber.
  def script(&block : FakeServer ->) : self
    spawn do
      block.call(self)
      @done.send(nil)
    rescue ex
      @server.close # unblock a client waiting for a reply that will never come
      @done.send(ex)
    end
    self
  end

  # Sends a line (CRLF is appended).
  def send(line : String) : Nil
    @server << line << "\r\n"
    @server.flush
  end

  # Sends raw data without adding CRLF.
  def send_raw(data : String | Bytes) : Nil
    @server.write(data.to_slice)
    @server.flush
  end

  # Reads one line from the client and returns it without CRLF.
  def read_line : String
    line = @server.gets("\r\n", chomp: true)
    raise "Fake server: client closed the connection" unless line
    line
  end

  # Reads exactly `count` bytes from the client.
  def read_bytes(count : Int) : String
    bytes = Bytes.new(count)
    @server.read_fully(bytes)
    String.new(bytes)
  end

  # Reads one line and fails unless it equals `expected` (or matches it, for a Regex).
  def expect(expected : String | Regex) : String
    line = read_line
    ok = expected.is_a?(Regex) ? expected.matches?(line) : line == expected
    raise "Fake server expected #{expected.inspect}, got #{line.inspect}" unless ok
    line
  end

  def close : Nil
    @server.close
  end

  # Waits for the script to end and re-raises its failure, if any.
  def finish(timeout : Time::Span = 5.seconds) : Nil
    select
    when ex = @done.receive
      raise ex if ex
    when timeout(timeout)
      raise "Fake server script did not finish within #{timeout}"
    end
  end
end
