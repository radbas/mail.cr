require "socket"
require "openssl"
require "../error"
require "../log"

module Radbas::Mail::Transport
  enum TLS
    # Plain TCP.
    None
    # Plain TCP, upgraded by the protocol client (SMTP STARTTLS, IMAP STARTTLS).
    StartTLS
    # TLS from the first byte (RFC 8314).
    Implicit
  end

  # A line-oriented byte stream over TCP, with optional TLS.
  #
  # All I/O failures are raised as `ConnectionError`, after which the connection is closed.
  # Wire traffic is logged at `debug` level; writes flagged as `sensitive` are redacted.
  #
  # One fiber may read while another writes (as `IMAP::Client` does); `#close` may be
  # called from any fiber. Over TLS, reading and writing on different threads relies on
  # OpenSSL tolerating concurrent `SSL_read` and `SSL_write` on one connection, which it
  # does not formally guarantee.
  class Connection
    DEFAULT_MAX_LINE_LENGTH = 1024 * 1024

    # Bytes logged per write before the rest is elided.
    LOG_LIMIT = 512

    getter? tls : Bool = false
    property max_line_length : Int32 = DEFAULT_MAX_LINE_LENGTH

    @tcp : TCPSocket?
    # Atomic, because a protocol reader fiber and the caller may close at the same time.
    @closed = Atomic(Bool).new(false)

    # Opens a TCP connection. With `TLS::Implicit` the TLS handshake happens immediately;
    # `TLS::StartTLS` opens a plain connection that the caller upgrades with `#starttls`.
    def self.open(
      host : String,
      port : Int32,
      tls : TLS = TLS::None,
      connect_timeout : Time::Span? = 30.seconds,
      read_timeout : Time::Span? = 5.minutes,
      tls_context : OpenSSL::SSL::Context::Client? = nil,
    ) : self
      tcp = TCPSocket.new(
        host,
        port,
        connect_timeout: connect_timeout,
      )
      tcp.read_timeout = read_timeout
      tcp.sync = false
      conn = new(tcp, host)
      conn.starttls(tls_context || OpenSSL::SSL::Context::Client.new) if tls.implicit?
      conn
    rescue ex : IO::Error | Socket::Error | OpenSSL::Error
      raise ConnectionError.new("Cannot connect to #{host}:#{port}: #{ex.message}", cause: ex)
    end

    # Wraps an existing IO, for example one end of a `UNIXSocket.pair` in specs.
    def initialize(@io : IO, @host : String? = nil)
      @tcp = @io.as?(TCPSocket)
    end

    # Sets the read timeout of the underlying TCP socket (`nil` waits forever).
    def read_timeout=(timeout : Time::Span?)
      @tcp.try &.read_timeout = timeout
    end

    # Reads one line and returns it without the trailing CRLF (a bare LF is tolerated).
    # Raises `ProtocolError` if the line exceeds `max_line_length`.
    def read_line : String
      line = io_op { @io.gets('\n', @max_line_length + 2) }
      raise eof_error unless line
      unless line.ends_with?('\n')
        raise eof_error if line.bytesize < @max_line_length + 2
        close
        raise ProtocolError.new("Line exceeds #{@max_line_length} bytes")
      end
      line = line.byte_slice(0, line.bytesize - (line.ends_with?("\r\n") ? 2 : 1))
      Log.debug { "S: #{elide(line)}" }
      line
    end

    # Reads exactly `count` bytes.
    def read_bytes(count : Int) : Bytes
      bytes = Bytes.new(count)
      io_op { @io.read_fully(bytes) }
      Log.debug { "S: <#{count} bytes>" }
      bytes
    rescue IO::EOFError
      raise eof_error
    end

    # Copies exactly `count` bytes to `to`, without buffering them in memory.
    def copy_bytes(count : Int, to : IO) : Nil
      copied = io_op do
        IO.copy(
          @io,
          to,
          count,
        )
      end
      raise eof_error if copied < count
      Log.debug { "S: <#{count} bytes>" }
    end

    # Writes a string. With `sensitive: true` the log shows `<redacted>` instead of the data.
    def write(data : String, sensitive : Bool = false) : Nil
      Log.debug { "C: #{sensitive ? "<redacted>" : elide(data.chomp)}" }
      io_op { @io << data }
    end

    # Writes raw bytes (logged by size only).
    def write(data : Bytes) : Nil
      Log.debug { "C: <#{data.size} bytes>" }
      io_op { @io.write(data) }
    end

    # Copies everything from `from` to the connection (logged by size only).
    def write(from : IO) : Nil
      copied = io_op { IO.copy(from, @io) }
      Log.debug { "C: <#{copied} bytes>" }
    end

    def flush : Nil
      io_op { @io.flush }
    end

    # Upgrades the connection to TLS. The hostname given to `.open` is used for SNI and
    # certificate verification.
    def starttls(context : OpenSSL::SSL::Context::Client = OpenSSL::SSL::Context::Client.new) : Nil
      raise ConnectionError.new("Connection is already using TLS") if @tls
      io_op do
        @io = OpenSSL::SSL::Socket::Client.new(
          @io,
          context: context,
          sync_close: true,
          hostname: @host,
        )
      end
      @tls = true
      Log.debug { "TLS established" }
    end

    def closed? : Bool
      @closed.get
    end

    def close : Nil
      return if @closed.swap(true)
      @io.close
    rescue IO::Error | OpenSSL::Error
      # Already broken; nothing left to release.
    end

    private def io_op(&)
      raise ConnectionError.new("Connection is closed") if closed?
      yield
    rescue IO::EOFError
      raise eof_error
    rescue ex : IO::Error | OpenSSL::Error
      close
      raise ConnectionError.new(ex.message || ex.class.name, cause: ex)
    end

    private def eof_error : ConnectionError
      close
      ConnectionError.new("Unexpected EOF")
    end

    private def elide(text : String) : String
      text.bytesize > LOG_LIMIT ? "#{text.byte_slice(0, LOG_LIMIT)}… <#{text.bytesize} bytes>" : text
    end
  end
end
