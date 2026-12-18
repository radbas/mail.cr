require "./response"
require "./parser"
require "./encoder"
require "./event"

module Radbas::Mail::IMAP
  # The protocol machinery behind the public commands in `client.cr`: session setup,
  # the reader fiber, command transmission with literals, and the IDLE loop.
  class Client
    # A command waiting for its tagged completion. The reader fiber collects the
    # untagged responses meanwhile and delivers continuations, the completion or a
    # connection failure through the channel.
    private class Pending
      getter tag : String
      getter untagged = [] of Untagged
      getter channel = Channel(Tagged | Continuation | Exception).new(8)

      def initialize(@tag : String)
      end
    end

    # How a running IDLE ended.
    private enum IdleEnd
      # `#done` was called.
      Done
      # `idle_interval` passed; IDLE is re-issued.
      Timeout
      # The server sent the tagged completion on its own.
      ServerEnded
    end

    # Reads the greeting and performs STARTTLS, before the reader fiber runs.
    private def setup(starttls : Bool, tls_context : OpenSSL::SSL::Context::Client?) : Nil
      greeting = @parser.read
      unless greeting.is_a?(Untagged) && greeting.name.in?("OK", "PREAUTH", "BYE")
        raise ProtocolError.new("Invalid greeting")
      end
      raise ConnectionError.new("Server refused the connection: #{greeting.text}") if greeting.name == "BYE"
      @greeting = greeting
      update_capabilities(greeting)
      return unless starttls
      raise ConnectionError.new("Cannot use STARTTLS after PREAUTH") if greeting.name == "PREAUTH"
      sync_command("CAPABILITY") unless @capabilities
      unless @capabilities.try &.includes?("STARTTLS")
        raise ConnectionError.new("Server does not support STARTTLS")
      end
      tagged = sync_command("STARTTLS")
      raise CommandError.new(tagged) unless tagged.ok?
      @capabilities = nil
      @connection.starttls(tls_context || OpenSSL::SSL::Context::Client.new)
    end

    # A command sent before the reader fiber runs.
    private def sync_command(name : String) : Tagged
      tag = next_tag
      send_line("#{tag} #{name}")
      loop do
        response = @parser.read
        raise ProtocolError.new("Unexpected continuation") if response.is_a?(Continuation)
        update_capabilities(response)
        next unless response.is_a?(Tagged)
        raise ProtocolError.new("Unexpected tag #{response.tag}") unless response.tag == tag
        return response
      end
    end

    private def send_line(line : String, sensitive : Bool = false) : Nil
      @connection.write("#{line}\r\n", sensitive: sensitive)
      @connection.flush
    end

    private def read_loop : Nil
      loop { dispatch(@parser.read) }
    rescue ex
      shutdown(ex)
    end

    # Routes a response to the waiting command and publishes its event.
    private def dispatch(response : Response) : Nil
      pending = @state_lock.synchronize { @pending }
      case response
      when Continuation
        raise ProtocolError.new("Unexpected continuation: #{response.text}") unless pending
        pending.channel.send(response)
      when Tagged
        unless pending && pending.tag == response.tag
          raise ProtocolError.new("Unexpected tag #{response.tag}")
        end
        update_capabilities(response)
        end_command(pending)
        publish(Event.from(response))
        pending.channel.send(response)
      when Untagged
        update_capabilities(response)
        @bye = response.text if response.name == "BYE"
        pending.try &.untagged.<<(response)
        publish(Event.from(response))
      end
    end

    private def publish(event : Event?) : Nil
      return unless event
      # Snapshot under the lock; the callbacks run without it.
      handlers, idle_handler = @state_lock.synchronize { {@handlers, @idle_handler} }
      handlers.each { |handler| notify(handler, event) }
      idle_handler.try { |handler| notify(handler, event) }
    end

    private def notify(handler : Event ->, event : Event) : Nil
      handler.call(event)
    rescue ex
      Log.error(exception: ex) { "IMAP event callback failed" }
    end

    # Ends the session after the reader fiber failed: wakes a waiting command and
    # publishes `Event::Disconnected`.
    private def shutdown(error : Exception) : Nil
      pending = @state_lock.synchronize do
        @closed = true
        @pending.tap { @pending = nil }
      end
      @connection.close
      reported = disconnect_error(error)
      publish(Event::Disconnected.new(reported))
      pending.try &.channel.send(reported || ConnectionError.new("Connection closed"))
      @reader_done.close
    end

    # The error to report for a disconnect: `nil` after `#logout` or `#close`, and the
    # server's BYE text if it sent one.
    private def disconnect_error(error : Exception) : Exception?
      return if @state_lock.synchronize { @closing }
      bye = @bye
      return error unless error.is_a?(ConnectionError) && bye
      ConnectionError.new("Server closed the connection: #{bye}", cause: error)
    end

    private def update_capabilities(response : Response) : Nil
      return unless data = capability_data(response)
      capabilities = data.compact_map(&.as?(String).try(&.upcase))
      @state_lock.synchronize { @capabilities = capabilities }
    end

    # The list of a `* CAPABILITY` response or of a `[CAPABILITY ...]` response code.
    private def capability_data(response : Response) : Array(Value)?
      case response
      when Untagged
        return response.data if response.name == "CAPABILITY"
        code = response.code
      when Tagged
        code = response.code
      end
      code.data if code && code.name == "CAPABILITY"
    end

    private def next_tag : String
      "a#{@tag += 1}"
    end

    # Runs a command and raises `CommandError` on NO/BAD.
    private def run(sensitive : Bool = false, & : Encoder ->) : {Array(Untagged), Tagged}
      untagged, tagged = execute(sensitive) { |encoder| yield encoder }
      raise CommandError.new(tagged) unless tagged.ok?
      {untagged, tagged}
    end

    # Sends a command built by the block and waits for its completion.
    private def execute(sensitive : Bool = false, & : Encoder ->) : {Array(Untagged), Tagged}
      @command_mutex.synchronize do
        encoder = Encoder.new(utf8?)
        yield encoder
        parts = encoder.parts
        # Looked up before the command starts, because the lookup may send CAPABILITY.
        mode = parts.any?(Encoder::Literal) ? literal_mode : Encoder::LiteralMode::Sync
        pending = begin_command(next_tag)
        begin
          tagged = transmit(
            pending,
            parts,
            sensitive,
            mode,
          )
          {pending.untagged, tagged || wait_tagged(pending)}
        ensure
          end_command(pending)
        end
      end
    end

    private def literal_mode : Encoder::LiteralMode
      return Encoder::LiteralMode::Plus if capable?("LITERAL+")
      return Encoder::LiteralMode::Minus if capable?("LITERAL-")
      Encoder::LiteralMode::Sync
    end

    # Writes the command. Returns the tagged response if the server rejected the
    # command while the client waited to send a literal.
    private def transmit(
      pending : Pending,
      parts : Array(String | Encoder::Literal),
      sensitive : Bool,
      literal_mode : Encoder::LiteralMode,
    ) : Tagged?
      last = parts.size - 1
      parts.each_with_index do |part, index|
        case part
        in String
          text = index == 0 ? "#{pending.tag} #{part}" : part
          text += "\r\n" if index == last
          @connection.write(text, sensitive: sensitive)
        in Encoder::Literal
          prefix, sync = Encoder.literal_prefix(part, literal_mode)
          @connection.write(prefix, sensitive: sensitive)
          if sync && (rejection = await_continuation(pending))
            return rejection
          end
          write_literal(part)
        end
      end
      @connection.flush
      nil
    rescue ex : ArgumentError
      @connection.close # the command is half-written
      raise ex
    end

    # Waits for the `+` before a synchronizing literal. Returns the tagged response
    # if the server rejected the command instead.
    private def await_continuation(pending : Pending) : Tagged?
      @connection.flush
      response = receive(pending)
      response if response.is_a?(Tagged)
    end

    private def write_literal(literal : Encoder::Literal) : Nil
      case data = literal.data
      in Bytes
        @connection.write(data)
      in IO
        sized = IO::Sized.new(data, literal.size)
        @connection.write(sized)
        raise ArgumentError.new("IO ended before #{literal.size} bytes") if sized.read_remaining > 0
      end
    end

    private def begin_command(tag : String) : Pending
      pending = Pending.new(tag)
      @state_lock.synchronize do
        raise ConnectionError.new("Connection is closed") if @closed
        @pending = pending
      end
      pending
    end

    private def end_command(pending : Pending) : Nil
      @state_lock.synchronize { @pending = nil if @pending.same?(pending) }
    end

    private def receive(pending : Pending) : Tagged | Continuation
      message = pending.channel.receive
      raise message if message.is_a?(Exception)
      message
    end

    private def wait_tagged(pending : Pending) : Tagged
      loop do
        response = receive(pending)
        return response if response.is_a?(Tagged)
      end
    end

    # One IDLE command. Returns true if it should be re-issued.
    private def idle_once : Bool
      pending = begin_command(next_tag)
      begin
        send_line("#{pending.tag} IDLE")
        response = receive(pending)
        if response.is_a?(Tagged) # the server refused IDLE
          raise CommandError.new(response) unless response.ok?
          return false
        end
        ending = wait_idle_end(pending)
        return false if ending.server_ended?
        send_line("DONE")
        tagged = wait_tagged(pending)
        raise CommandError.new(tagged) unless tagged.ok?
        ending.timeout?
      ensure
        end_command(pending)
      end
    end

    private def wait_idle_end(pending : Pending) : IdleEnd
      loop do
        select
        when @idle_done.receive
          return IdleEnd::Done
        when message = pending.channel.receive
          raise message if message.is_a?(Exception)
          next unless message.is_a?(Tagged)
          raise CommandError.new(message) unless message.ok?
          return IdleEnd::ServerEnded
        when timeout(@idle_interval)
          return IdleEnd::Timeout
        end
      end
    end

    # Drops a `#done` signal that arrived after IDLE had already ended.
    private def discard_idle_done : Nil
      select
      when @idle_done.receive
      else
      end
    end
  end
end
