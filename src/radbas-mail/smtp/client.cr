require "base64"
require "openssl"
require "../error"
require "../transport/connection"
require "../sasl/mechanism"
require "./response"
require "./data_encoder"

module Radbas::Mail::SMTP
  # An SMTP submission session (RFC 5321) with STARTTLS, AUTH, SIZE, 8BITMIME and SMTPUTF8.
  #
  # ```
  # SMTP::Client.open(
  #   "smtp.example.com",
  #   587,
  #   helo_domain: "client.example.com",
  # ) do |smtp|
  #   smtp.authenticate(SASL::Plain.new("john@example.com", "secret"))
  #   smtp.send(
  #     "john@example.com",
  #     ["jane@example.com"],
  #     message_bytes,
  #   )
  # end
  # ```
  #
  # The client is synchronous: use one client per fiber. Socket and TLS failures raise
  # `ConnectionError` and close the connection; 4xx/5xx replies raise `ResponseError` and
  # leave the session usable.
  class Client
    # Bytes read from a data IO per chunk while streaming DATA.
    CHUNK_SIZE = 16 * 1024

    # The server greeting (always code 220).
    getter greeting : Response

    # The EHLO keywords (upper case) mapped to their parameters, for example
    # `{"SIZE" => ["35882577"], "AUTH" => ["PLAIN", "LOGIN"], "8BITMIME" => []}`.
    # Empty if the server only understood HELO. Legacy `AUTH=…` lines are merged into `AUTH`.
    getter capabilities = {} of String => Array(String)

    getter connection : Transport::Connection

    # Connects, reads the greeting, sends EHLO and, with `TLS::StartTLS`, upgrades the
    # connection and repeats EHLO. `TLS::Implicit` starts TLS right away (RFC 8314).
    def self.open(
      host : String,
      port : Int32,
      tls : Transport::TLS = Transport::TLS::StartTLS,
      helo_domain : String = "localhost",
      tls_context : OpenSSL::SSL::Context::Client? = nil,
      connect_timeout : Time::Span? = 30.seconds,
      read_timeout : Time::Span? = 5.minutes,
    ) : Client
      connection = Transport::Connection.open(
        host,
        port,
        tls: tls,
        connect_timeout: connect_timeout,
        read_timeout: read_timeout,
        tls_context: tls_context,
      )
      begin
        new(
          connection,
          helo_domain: helo_domain,
          tls: tls,
          tls_context: tls_context,
        )
      rescue ex
        connection.close
        raise ex
      end
    end

    # Like `.open`, but yields the client and ends the session after the block, also
    # when it raises: it sends QUIT and closes the connection. QUIT is skipped if the
    # connection is already closed (for example after a `ConnectionError`).
    def self.open(
      host : String,
      port : Int32,
      tls : Transport::TLS = Transport::TLS::StartTLS,
      helo_domain : String = "localhost",
      tls_context : OpenSSL::SSL::Context::Client? = nil,
      connect_timeout : Time::Span? = 30.seconds,
      read_timeout : Time::Span? = 5.minutes,
      &
    )
      client = open(
        host,
        port,
        tls: tls,
        helo_domain: helo_domain,
        tls_context: tls_context,
        connect_timeout: connect_timeout,
        read_timeout: read_timeout,
      )
      begin
        yield client
      ensure
        begin
          client.quit unless client.closed?
        rescue Error
          # The session is ending anyway; keep the block's result or exception.
        end
        client.close
      end
    end

    # Starts a session on an open connection: reads the greeting and sends EHLO.
    # With `TLS::StartTLS` the connection is upgraded unless it already uses TLS.
    # The caller owns `connection` and closes it if this raises.
    def initialize(
      @connection : Transport::Connection,
      @helo_domain : String = "localhost",
      tls : Transport::TLS = Transport::TLS::None,
      tls_context : OpenSSL::SSL::Context::Client? = nil,
    )
      Client.check_helo_domain(@helo_domain)
      @greeting = expect(read_response, 220)
      ehlo
      starttls(tls_context) if tls.start_tls? && !@connection.tls?
    end

    # Whether the server advertised the EHLO keyword `name` (case-insensitive).
    def capability?(name : String) : Bool
      capabilities.has_key?(name.upcase)
    end

    # The SIZE limit in bytes, or `nil` if the server advertised none (or `SIZE 0`).
    def max_size : Int64?
      capabilities["SIZE"]?.try(&.first?).try(&.to_i64?).try { |size| size > 0 ? size : nil }
    end

    # The advertised SASL mechanisms, for example `["PLAIN", "LOGIN"]`.
    def auth_mechanisms : Array(String)
      capabilities["AUTH"]? || [] of String
    end

    def starttls? : Bool
      capability?("STARTTLS")
    end

    def eight_bit_mime? : Bool
      capability?("8BITMIME")
    end

    def smtputf8? : Bool
      capability?("SMTPUTF8")
    end

    def enhanced_status_codes? : Bool
      capability?("ENHANCEDSTATUSCODES")
    end

    # Whether the connection uses TLS.
    def tls? : Bool
      @connection.tls?
    end

    def closed? : Bool
      @connection.closed?
    end

    # Authenticates with a SASL mechanism (RFC 4954). The initial response, if any, is
    # sent with the AUTH command (`=` when empty); each 334 challenge is Base64-decoded,
    # answered by the mechanism and the answer Base64-encoded. Credentials are redacted
    # in the log. Raises `AuthenticationError` with the server text unless the reply is 235.
    def authenticate(mechanism : SASL::Mechanism) : Response
      line = "AUTH #{mechanism.name}"
      initial = mechanism.initial_response
      line += " #{initial.empty? ? "=" : Base64.strict_encode(initial)}" if initial
      response = exchange(line, sensitive: !initial.nil?)

      while response.code == 334
        answer = mechanism.respond(decode_challenge(response))
        response = exchange(Base64.strict_encode(answer), sensitive: true)
      end

      return response if response.code == 235
      raise AuthenticationError.new("SMTP authentication failed: #{response}")
    end

    # Sends one message and returns the final reply to DATA.
    #
    # - `from` may be empty for the null reverse-path (`MAIL FROM:<>`).
    # - `data` is the complete message (headers and body). An IO is streamed in chunks and
    #   never loaded into memory. It is dot-stuffed, bare LF/CR become CRLF, and a final CRLF
    #   is added if missing (see `DataEncoder`).
    # - `SIZE=` is sent for `String`/`Bytes` data if the server supports SIZE.
    # - `BODY=8BITMIME` is sent if the server supports it and the data has 8-bit bytes. For an
    #   IO pass `eight_bit: true`; `nil` detects it for `String`/`Bytes` and means `false` for IO.
    # - `SMTPUTF8` is sent if an address is non-ASCII and the server supports it.
    #
    # Every recipient is tried. By default a refused recipient aborts the transaction with
    # RSET and raises `RecipientsError`, which lists every refused recipient; nobody gets
    # the message. With `partial: true` the message goes to the accepted recipients and
    # the refused ones are returned in `SendResult#rejected`; only when all are refused is
    # `RecipientsError` raised. Each refusal keeps its `Response`, so a transient (4xx)
    # one can be retried later, addressed to the refused recipients only.
    #
    # If MAIL, DATA or the final reply fails, or a RCPT gets 421 (the server is closing),
    # the transaction is aborted with RSET and `ResponseError` is raised. Raises
    # `ArgumentError` for addresses containing CR, LF, NUL, `<` or `>`, an empty recipient
    # or no recipients.
    def send(
      from : String,
      recipients : Enumerable(String),
      data : String | Bytes | IO,
      eight_bit : Bool? = nil,
      partial : Bool = false,
    ) : SendResult
      check_address(from)
      to = recipients.to_a
      raise ArgumentError.new("No recipients") if to.empty?
      to.each do |rcpt|
        check_address(rcpt)
        raise ArgumentError.new("Empty recipient") if rcpt.empty?
      end

      io, size, has_8bit = message_source(data)
      eight_bit = has_8bit if eight_bit.nil?
      params = mail_params(
        from,
        to,
        size,
        eight_bit,
      )

      begin
        expect(exchange("MAIL FROM:<#{from}>#{params}"), 250)
        accepted, rejected = send_recipients(to)
        if !rejected.empty? && (!partial || accepted == 0)
          raise RecipientsError.new(rejected)
        end
        expect(exchange("DATA"), 354)
        write_data(io)
        SendResult.new(expect(read_response, 250), rejected)
      rescue ex : ResponseError
        abort_transaction
        raise ex
      end
    end

    # Aborts the current mail transaction.
    def rset : Response
      expect(exchange("RSET"), 250)
    end

    # Does nothing; useful to keep the connection alive or to check it.
    def noop : Response
      expect(exchange("NOOP"), 250)
    end

    # Ends the session with QUIT and closes the connection, also when the reply is not 221.
    def quit : Response
      expect(exchange("QUIT"), 221)
    ensure
      close
    end

    # Closes the connection without QUIT.
    def close : Nil
      @connection.close
    end

    # Escape hatch: sends a raw command line (without CRLF) and returns the reply.
    # Raises `ResponseError` on a 4xx/5xx reply.
    def command(line : String) : Response
      if line.each_char.any?(&.in?('\r', '\n', '\0'))
        raise ArgumentError.new("Invalid character in command: #{line.inspect}")
      end
      response = exchange(line)
      raise ResponseError.new(response) if response.code >= 400
      response
    end

    # Raises `ArgumentError` unless *domain* is a usable EHLO/HELO argument.
    protected def self.check_helo_domain(domain : String) : Nil
      return unless domain.empty? || domain.each_char.any?(&.ascii_whitespace?)
      raise ArgumentError.new("Invalid helo_domain: #{domain.inspect}")
    end

    # The data as IO, with its size if known and whether it has 8-bit bytes.
    private def message_source(data : String | Bytes | IO) : {IO, Int32?, Bool}
      case data
      in String then {IO::Memory.new(data), data.bytesize, !data.ascii_only?}
      in Bytes  then {IO::Memory.new(data, false), data.size, data.any? { |byte| byte >= 0x80 }}
      in IO     then {data, nil, false}
      end
    end

    # The MAIL FROM parameters: SIZE, BODY and SMTPUTF8, as supported and needed.
    private def mail_params(
      from : String,
      to : Array(String),
      size : Int32?,
      eight_bit : Bool,
    ) : String
      String.build do |str|
        str << " SIZE=" << size if size && capability?("SIZE")
        str << " BODY=8BITMIME" if eight_bit && eight_bit_mime?
        str << " SMTPUTF8" if smtputf8? && !(from.ascii_only? && to.all?(&.ascii_only?))
      end
    end

    # Sends RCPT for every recipient; returns the number accepted and the refused ones.
    private def send_recipients(to : Array(String)) : {Int32, Hash(String, Response)}
      rejected = {} of String => Response
      accepted = 0
      to.each do |rcpt|
        response = exchange("RCPT TO:<#{rcpt}>")
        raise ResponseError.new(response) if response.code == 421
        if response.code.in?(250, 251)
          accepted += 1
        else
          rejected[rcpt] = response
        end
      end
      {accepted, rejected}
    end

    private def ehlo : Nil
      response = exchange("EHLO #{@helo_domain}")
      if response.permanent_failure?
        expect(exchange("HELO #{@helo_domain}"), 250)
        @capabilities = {} of String => Array(String)
      else
        @capabilities = parse_capabilities(expect(response, 250))
      end
    end

    private def parse_capabilities(response : Response) : Hash(String, Array(String))
      caps = {} of String => Array(String)
      response.lines.skip(1).each do |line|
        keyword, *params = line.split
        next unless keyword
        # Legacy "AUTH=LOGIN PLAIN" form.
        keyword, eq, first = keyword.partition('=')
        params.unshift(first) unless eq.empty? || first.empty?
        keyword = keyword.upcase
        params = params.map(&.upcase) if keyword == "AUTH"
        caps[keyword] = ((caps[keyword]? || [] of String) + params).uniq
      end
      caps
    end

    # Never falls back to plain text: a server without STARTTLS is an error.
    private def starttls(context : OpenSSL::SSL::Context::Client?) : Nil
      unless starttls?
        close
        raise ConnectionError.new("Server does not support STARTTLS")
      end
      expect(exchange("STARTTLS"), 220)
      @connection.starttls(context || OpenSSL::SSL::Context::Client.new)
      ehlo
    end

    private def write_data(io : IO) : Nil
      buffer = IO::Memory.new
      encoder = DataEncoder.new(buffer)
      chunk = Bytes.new(CHUNK_SIZE)
      while (count = io.read(chunk)) > 0
        encoder.write(chunk[0, count])
        @connection.write(buffer.to_slice)
        buffer.clear
      end
      encoder.finish
      @connection.write(buffer.to_slice)
      @connection.flush
    rescue ex
      # A failure while reading the data leaves the server inside DATA; the session is lost.
      close
      raise ex
    end

    # The decoded text of a 334 challenge. Invalid Base64 ends the session.
    private def decode_challenge(response : Response) : String
      Base64.decode_string(response.lines.first)
    rescue ex : Base64::Error
      close
      raise ProtocolError.new("Invalid Base64 in AUTH challenge: #{response.lines.first.inspect}", cause: ex)
    end

    private def abort_transaction : Nil
      rset unless closed?
    rescue Error
      # Keep the original error.
    end

    private def exchange(line : String, sensitive : Bool = false) : Response
      @connection.write("#{line}\r\n", sensitive: sensitive)
      @connection.flush
      read_response
    end

    private def read_response : Response
      Response.read(@connection)
    rescue ex : ProtocolError
      close
      raise ex
    end

    private def expect(response : Response, *codes : Int32) : Response
      raise ResponseError.new(response) unless codes.includes?(response.code)
      response
    end

    # Prevents command injection through addresses.
    private def check_address(address : String) : Nil
      if address.each_char.any?(&.in?('\r', '\n', '\0', '<', '>'))
        raise ArgumentError.new("Invalid character in address: #{address.inspect}")
      end
    end
  end
end
