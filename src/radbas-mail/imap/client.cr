require "base64"
require "openssl"
require "../error"
require "../log"
require "../transport/connection"
require "../sasl/mechanism"
require "./parser"
require "./types"
require "./encoder"

module Radbas::Mail::IMAP
  # A tagged NO or BAD completion. The session stays usable.
  class CommandError < Error
    getter response : Tagged

    def initialize(@response : Tagged)
      super([@response.status, @response.code, @response.text].compact.join(' ').strip)
    end
  end

  # One IMAP session (RFC 3501/9051) with typed results and push events.
  #
  # ```
  # IMAP::Client.open("imap.example.com", tls: :implicit) do |imap|
  #   imap.login("john@example.com", "secret")
  #   imap.on_event { |event| events.send(event) }
  #   status = imap.select("INBOX")
  #   uids = imap.uid_search("UNSEEN")
  #   imap.uid_fetch(uids, ["FLAGS", "ENVELOPE", "BODYSTRUCTURE"]).each do |message|
  #     puts message.envelope.try &.subject
  #   end
  # end
  # ```
  #
  # Concurrency: after the greeting, one reader fiber reads and parses all responses.
  # Public methods are serialized by a mutex; each sends its command, waits for its
  # tagged completion and returns the untagged responses collected meanwhile, or raises
  # `CommandError`. Every untagged response is also published as an `Event` to the
  # `#on_event` callbacks. On a connection failure the client is closed, the callbacks
  # get `Event::Disconnected` and a waiting command raises `ConnectionError` (or the
  # `ProtocolError` that broke the stream).
  #
  # Message commands are UID-based; `#fetch` is the only sequence-number command.
  class Client
    # Read timeout used by `.open`. The server may stay silent during IDLE for up to
    # `idle_interval`, so this must be longer than that.
    DEFAULT_READ_TIMEOUT = 31.minutes

    # IDLE is re-issued after this long (RFC 2177 recommends less than 29 minutes).
    property idle_interval : Time::Span = 25.minutes

    getter connection : Transport::Connection

    # The server greeting (`* OK ...` or `* PREAUTH ...`).
    getter greeting : Untagged

    private class Pending
      getter tag : String
      getter untagged = [] of Untagged
      getter channel = Channel(Tagged | Continuation | Exception).new(8)

      def initialize(@tag : String)
      end
    end

    @mutex = Mutex.new(:reentrant)
    @lock = Mutex.new
    @pending : Pending?
    @tag = 0
    @capabilities : Array(String)?
    @enabled = Set(String).new
    @handlers = [] of Event ->
    @idle_handler : (Event ->)?
    @idling = false
    @done = Channel(Nil).new(1)
    @closed = false
    @closing = false
    @bye : String?
    @reader : Fiber?
    @reader_done = Channel(Nil).new

    # Connects, reads the greeting and, with `TLS::StartTLS`, upgrades the connection
    # (raising if the server does not offer STARTTLS). The port defaults to 993 for
    # implicit TLS and 143 otherwise.
    #
    # `read_timeout` must exceed `idle_interval` (see `DEFAULT_READ_TIMEOUT`).
    def self.open(host : String, port : Int32? = nil, tls : Transport::TLS = Transport::TLS::Implicit,
                  tls_context : OpenSSL::SSL::Context::Client? = nil,
                  connect_timeout : Time::Span? = 30.seconds,
                  read_timeout : Time::Span? = DEFAULT_READ_TIMEOUT) : self
      port ||= tls.implicit? ? 993 : 143
      connection = Transport::Connection.open(host, port, tls: tls, connect_timeout: connect_timeout,
        read_timeout: read_timeout, tls_context: tls_context)
      new(connection, starttls: tls.start_tls?, tls_context: tls_context)
    end

    # Like `.open`, yields the client and logs out and closes it afterwards.
    def self.open(host : String, port : Int32? = nil, tls : Transport::TLS = Transport::TLS::Implicit,
                  tls_context : OpenSSL::SSL::Context::Client? = nil,
                  connect_timeout : Time::Span? = 30.seconds,
                  read_timeout : Time::Span? = DEFAULT_READ_TIMEOUT, &)
      client = open(host, port, tls, tls_context, connect_timeout, read_timeout)
      begin
        yield client
      ensure
        client.logout
      end
    end

    # Starts a session on an open connection: reads the greeting, optionally performs
    # STARTTLS, then starts the reader fiber.
    def initialize(@connection : Transport::Connection, starttls : Bool = false,
                   tls_context : OpenSSL::SSL::Context::Client? = nil)
      @parser = Parser.new(@connection)
      @greeting = Untagged.new("OK")
      begin
        setup(starttls, tls_context)
      rescue ex
        @connection.close
        raise ex
      end
      @reader = spawn(name: "imap-reader") { read_loop }
    end

    # Registers a callback for server-pushed events. Callbacks run on the reader fiber
    # and must not call the client; forward events to a `Channel` instead.
    def on_event(&block : Event ->) : Nil
      @handlers << block
    end

    def closed? : Bool
      @lock.synchronize { @closed }
    end

    # The server capabilities, uppercased. Cached; refreshed after authentication.
    def capabilities : Array(String)
      @mutex.synchronize do
        run(&.atom("CAPABILITY")) unless @capabilities
        @capabilities ||= [] of String
      end
    end

    def capable?(capability : String) : Bool
      capabilities.includes?(capability.upcase)
    end

    # Extensions enabled with `#enable`, uppercased.
    def enabled : Set(String)
      @enabled.dup
    end

    # ENABLE (RFC 5161), for example `enable("QRESYNC")` or `enable("UTF8=ACCEPT")`.
    # Returns the capabilities the server enabled. With UTF8=ACCEPT mailbox names are
    # sent and decoded as UTF-8.
    def enable(*capabilities : String) : Array(String)
      untagged, _ = run do |encoder|
        encoder.atom("ENABLE")
        capabilities.each { |capability| encoder.atom(capability) }
      end
      enabled = untagged.select(&.name.==("ENABLED")).flat_map(&.data.compact_map(&.as?(String)))
      enabled.each { |capability| @enabled << capability.upcase }
      enabled
    end

    # ID (RFC 2971): sends the client fields and returns the server's.
    #
    # ```
    # imap.id(name: "my-mail-app", version: "1.0")
    # ```
    def id(**fields) : Hash(String, String?)
      hash = {} of String => String
      fields.each { |key, value| hash[key.to_s] = value.to_s }
      id(hash)
    end

    # :ditto:
    def id(fields : Hash(String, String)) : Hash(String, String?)
      untagged, _ = run do |encoder|
        encoder.atom("ID")
        if fields.empty?
          encoder.nil_value
        else
          encoder.list { fields.each { |key, value| encoder.string(key).string(value) } }
        end
      end
      result = {} of String => String?
      untagged.each do |response|
        next unless response.name == "ID"
        Decode.list(response.data[0]?).each_slice(2) do |pair|
          Decode.str(pair[0]).try { |key| result[key] = Decode.str(pair[1]?) }
        end
      end
      result
    end

    # LOGIN. Credentials are redacted in the log. Raises `AuthenticationError` if the
    # server rejects them or advertises LOGINDISABLED.
    def login(username : String, password : String) : Nil
      @mutex.synchronize do
        raise AuthenticationError.new("Server disabled LOGIN (LOGINDISABLED)") if capable?("LOGINDISABLED")
        untagged, tagged = execute(sensitive: true) do |encoder|
          encoder.atom("LOGIN").astring(username).astring(password)
        end
        authenticated(untagged, tagged)
      end
    end

    # AUTHENTICATE with a SASL mechanism. Uses SASL-IR when the server supports it.
    # Raises `AuthenticationError` on NO.
    def authenticate(mechanism : SASL::Mechanism) : Nil
      @mutex.synchronize do
        initial = mechanism.initial_response
        inline = !initial.nil? && capable?("SASL-IR")
        pending = begin_command(next_tag)
        begin
          line = "#{pending.tag} AUTHENTICATE #{mechanism.name}"
          if inline && initial
            line += initial.empty? ? " =" : " #{Base64.strict_encode(initial)}"
            initial = nil
          end
          @connection.write(line + "\r\n", sensitive: inline)
          @connection.flush
          tagged = loop do
            response = receive(pending)
            break response if response.is_a?(Tagged)
            # Without SASL-IR the initial response answers the first (empty) challenge.
            answer = initial || mechanism.respond(decode_challenge(response.text))
            initial = nil
            @connection.write(Base64.strict_encode(answer) + "\r\n", sensitive: true)
            @connection.flush
          end
          authenticated(pending.untagged, tagged)
        ensure
          end_command(pending)
        end
      end
    end

    # LOGOUT, then closes the connection. Errors are ignored.
    def logout : Nil
      return if closed?
      @closing = true
      begin
        run(&.atom("LOGOUT"))
      rescue Error
      end
      close
    end

    # Closes the connection without LOGOUT and waits briefly for the reader to stop.
    def close : Nil
      @closing = true
      @connection.close
      return if Fiber.current == @reader
      select
      when @reader_done.receive?
      when timeout(5.seconds)
      end
    end

    # NAMESPACE (RFC 2342).
    def namespace : Namespaces
      untagged, _ = run(&.atom("NAMESPACE"))
      response = untagged.find(&.name.==("NAMESPACE")) || raise ProtocolError.new("No NAMESPACE response")
      Namespaces.from(response)
    end

    # NOOP; lets the server report pending changes as events.
    def noop : Nil
      run(&.atom("NOOP"))
    end

    # LIST. Returns the mailboxes with their attributes, including SPECIAL-USE roles.
    def list(reference : String = "", pattern : String = "*") : Array(Mailbox)
      untagged, _ = run { |encoder| encoder.atom("LIST").mailbox(reference).mailbox(pattern) }
      untagged.select(&.name.==("LIST")).map { |response| Mailbox.from(response, utf8?) }
    end

    # SELECT. `condstore` adds the CONDSTORE parameter; `qresync` the QRESYNC
    # parameter (QRESYNC is enabled first if needed). With QRESYNC the server reports
    # expunged and changed messages as `Event::Vanished` and `Event::FlagsChanged`.
    def select(mailbox : String, condstore : Bool = false, qresync : QResync? = nil) : MailboxStatus
      open_mailbox("SELECT", mailbox, condstore, qresync)
    end

    # EXAMINE: like `#select`, but read-only.
    def examine(mailbox : String, condstore : Bool = false, qresync : QResync? = nil) : MailboxStatus
      open_mailbox("EXAMINE", mailbox, condstore, qresync)
    end

    # STATUS of a mailbox that need not be selected.
    def status(mailbox : String, items : Array(String) = %w(MESSAGES UIDNEXT UIDVALIDITY UNSEEN)) : MailboxStatus
      untagged, _ = run do |encoder|
        encoder.atom("STATUS").mailbox(mailbox).list { items.each { |item| encoder.atom(item) } }
      end
      response = untagged.find(&.name.==("STATUS")) || raise ProtocolError.new("No STATUS response")
      MailboxStatus.from_status(mailbox, response)
    end

    def create(mailbox : String) : Nil
      run(&.atom("CREATE").mailbox(mailbox))
    end

    def delete(mailbox : String) : Nil
      run(&.atom("DELETE").mailbox(mailbox))
    end

    def rename(mailbox : String, new_name : String) : Nil
      run(&.atom("RENAME").mailbox(mailbox).mailbox(new_name))
    end

    def subscribe(mailbox : String) : Nil
      run(&.atom("SUBSCRIBE").mailbox(mailbox))
    end

    def unsubscribe(mailbox : String) : Nil
      run(&.atom("UNSUBSCRIBE").mailbox(mailbox))
    end

    # CLOSE: expunges deleted messages and leaves the selected mailbox.
    def close_mailbox : Nil
      run(&.atom("CLOSE"))
    end

    # UNSELECT (RFC 3691): leaves the selected mailbox without expunging.
    def unselect : Nil
      run(&.atom("UNSELECT"))
    end

    # UID SEARCH. `criteria` is either a raw string sent as-is (`"UNSEEN SINCE
    # 1-Dec-2026"`), or an array of arguments that are encoded: strings become atoms
    # or quoted strings, `Time` a search date, `SequenceSet` a set, nested arrays
    # parenthesized groups. `CHARSET UTF-8` is added for non-ASCII strings.
    #
    # ```
    # imap.uid_search(["FROM", "John Doe", "SINCE", Time.utc(2026, 12, 1)])
    # ```
    def uid_search(criteria : String | Array) : Array(UInt32)
      untagged, _ = run do |encoder|
        encoder.atom("UID SEARCH")
        if criteria.is_a?(String)
          encoder.atom(criteria)
        else
          encoder.atom("CHARSET UTF-8") if !utf8? && non_ascii?(criteria)
          criteria.each { |item| encoder.arg(item) }
        end
      end
      untagged.select(&.name.==("SEARCH")).flat_map(&.data.compact_map(&.as?(String).try(&.to_u32?)))
    end

    # UID FETCH. `set` is a `SequenceSet`, UID, range, array of UIDs or set string;
    # `items` a raw item string (`"(FLAGS ENVELOPE)"`) or an array of items.
    # `changed_since` adds the CONDSTORE CHANGEDSINCE modifier.
    # Responses for the same message are merged; unsolicited FETCH responses without
    # UID are left out (they still arrive as events).
    def uid_fetch(set, items : String | Array(String), changed_since : UInt64? = nil) : Array(FetchResult)
      fetch_command("UID FETCH", SequenceSet.new(set), items, changed_since).select(&.uid)
    end

    # Sequence-number FETCH (the only command addressing messages by sequence number).
    def fetch(set, items : String | Array(String)) : Array(FetchResult)
      fetch_command("FETCH", SequenceSet.new(set), items, nil)
    end

    # Streams one section (`BODY.PEEK[section]`, or `BINARY.PEEK[section]` with
    # `binary`, which decodes the transfer encoding on the server) of one message into
    # `to` without buffering it. `partial` is `{offset, length}` or a range of octets.
    #
    # Returns the bytes written, or `nil` if the server returned no such message.
    # An error writing to `to` closes the connection, because the literal cannot be
    # skipped.
    def uid_fetch_section(uid : Int, section : String, to io : IO,
                          partial : Tuple(Int, Int) | Range(Int32, Int32) | Nil = nil, binary : Bool = false) : Int64?
      raise ArgumentError.new("Invalid section: #{section.inspect}") if section.includes?(']')
      name = binary ? "BINARY" : "BODY"
      origin = case partial
               in Tuple then "<#{partial[0]}.#{partial[1]}>"
               in Range
                 last = partial.excludes_end? ? partial.end : partial.end + 1
                 "<#{partial.begin}.#{last - partial.begin}>"
               in Nil then ""
               end
      sink = Parser::Sink.new("#{name}[#{section}]", io)
      @mutex.synchronize do
        @parser.sink = sink
        begin
          run(&.atom("UID FETCH").number(uid).atom("#{name}.PEEK[#{section}]#{origin}"))
        ensure
          @parser.sink = nil
        end
      end
      sink.found? ? sink.written : nil
    end

    # UID STORE. `silent` uses `FLAGS.SILENT`; `unchanged_since` adds the CONDSTORE
    # UNCHANGEDSINCE modifier, and UIDs that failed it are returned in `modified`.
    def uid_store(set, flags : Enumerable(String), mode : StoreMode = StoreMode::Add,
                  unchanged_since : UInt64? = nil, silent : Bool = true) : StoreResult
      untagged, tagged = run do |encoder|
        encoder.atom("UID STORE").sequence_set(SequenceSet.new(set))
        encoder.list { encoder.atom("UNCHANGEDSINCE").number(unchanged_since) } if unchanged_since
        prefix = mode.add? ? "+" : mode.remove? ? "-" : ""
        encoder.atom("#{prefix}FLAGS#{silent ? ".SILENT" : ""}").flags(flags)
      end
      modified = [] of UInt32
      if (code = tagged.code) && code.name == "MODIFIED"
        modified = Decode.str(code.data[0]?).try { |text| SequenceSet.new(text).to_a } || modified
      end
      StoreResult.new(merge_fetch(untagged).select(&.uid), modified)
    end

    # UID COPY. Returns the COPYUID mapping if the server supports UIDPLUS.
    def uid_copy(set, mailbox : String) : CopyUID?
      _, tagged = run(&.atom("UID COPY").sequence_set(SequenceSet.new(set)).mailbox(mailbox))
      CopyUID.from(tagged.code)
    end

    # UID MOVE (RFC 6851). Without MOVE it falls back to UID COPY, UID STORE
    # +FLAGS.SILENT (\Deleted) and UID EXPUNGE. The fallback needs UIDPLUS, because a
    # plain EXPUNGE would also remove other deleted messages; without either extension
    # an `Error` is raised before anything is changed.
    def uid_move(set, mailbox : String) : CopyUID?
      @mutex.synchronize do
        set = SequenceSet.new(set)
        if capable?("MOVE")
          untagged, tagged = run(&.atom("UID MOVE").sequence_set(set).mailbox(mailbox))
          untagged.each { |response| CopyUID.from(response.code).try { |copy| return copy } }
          CopyUID.from(tagged.code)
        elsif capable?("UIDPLUS")
          copy = uid_copy(set, mailbox)
          uid_store(set, [Flags::DELETED])
          uid_expunge(set)
          copy
        else
          raise Error.new("Server supports neither MOVE nor UIDPLUS; cannot move messages safely")
        end
      end
    end

    # UID EXPUNGE (UIDPLUS): permanently removes the given messages if they are
    # flagged `\Deleted`.
    def uid_expunge(set) : Nil
      run(&.atom("UID EXPUNGE").sequence_set(SequenceSet.new(set)))
    end

    # APPEND. `message` is the raw RFC 5322 message; an IO is streamed and needs `size`
    # unless it is an `IO::Memory` or `File`. A synchronizing literal waits for the
    # server's `+`; LITERAL+ (or LITERAL- for small messages) avoids the round trip.
    # `binary` sends a BINARY literal (`~{n}`), for messages with binary content.
    # Returns the APPENDUID if the server supports UIDPLUS.
    def append(mailbox : String, message : String | Bytes | IO, flags : Enumerable(String)? = nil,
               date : Time? = nil, size : Int? = nil, binary : Bool = false) : AppendUID?
      @mutex.synchronize do
        raise Error.new("Server does not support BINARY") if binary && !capable?("BINARY")
        data, length = case message
                       in String then {message.to_slice, message.bytesize.to_i64}
                       in Bytes  then {message, message.size.to_i64}
                       in IO     then {message, (size || io_size(message)).to_i64}
                       end
        _, tagged = run do |encoder|
          encoder.atom("APPEND").mailbox(mailbox)
          encoder.flags(flags) if flags
          encoder.date_time(date) if date
          encoder.literal(data, length, binary)
        end
        AppendUID.from(tagged.code)
      end
    end

    # IDLE (RFC 2177). Blocks until `#done` is called (from another fiber or from the
    # block) or the server ends it. Meanwhile changes arrive as events, at the
    # `#on_event` callbacks and the block, both on the reader fiber. IDLE is re-issued
    # every `idle_interval`.
    def idle(&block : Event ->) : Nil
      @mutex.synchronize do
        @idle_handler = block
        @idling = true
        begin
          while idle_once
          end
        ensure
          @idling = false
          @idle_handler = nil
          select
          when @done.receive
          else
          end
        end
      end
    end

    # :ditto:
    def idle : Nil
      idle { }
    end

    # Ends a running `#idle`. Does nothing when no IDLE is running.
    def done : Nil
      return unless @idling
      select
      when @done.send(nil)
      else
      end
    end

    # Sends any command and returns its untagged responses followed by the tagged
    # completion; raises `CommandError` on NO/BAD. `name` is sent as-is (it may contain
    # spaces, like `"UID EXPUNGE"`); arguments are encoded like search criteria (see
    # `Encoder#arg`), `Atom` is sent as-is and `Bytes` as a literal.
    def command(name : String, *args) : Array(Response)
      untagged, tagged = run do |encoder|
        encoder.atom(name)
        args.each { |arg| encoder.arg(arg) }
      end
      untagged.map(&.as(Response)) << tagged
    end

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
      @connection.write("#{tag} #{name}\r\n")
      @connection.flush
      loop do
        response = @parser.read
        raise ProtocolError.new("Unexpected continuation") if response.is_a?(Continuation)
        update_capabilities(response)
        next unless response.is_a?(Tagged)
        raise ProtocolError.new("Unexpected tag #{response.tag}") unless response.tag == tag
        return response
      end
    end

    private def read_loop : Nil
      loop { dispatch(@parser.read) }
    rescue ex
      shutdown(ex)
    end

    private def dispatch(response : Response) : Nil
      pending = @lock.synchronize { @pending }
      case response
      when Continuation
        raise ProtocolError.new("Unexpected continuation: #{response.text}") unless pending
        pending.channel.send(response)
      when Tagged
        unless pending && pending.tag == response.tag
          raise ProtocolError.new("Unexpected tag #{response.tag}")
        end
        update_capabilities(response)
        @lock.synchronize { @pending = nil if @pending.same?(pending) }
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
      @handlers.each { |handler| notify(handler, event) }
      @idle_handler.try { |handler| notify(handler, event) }
    end

    private def notify(handler : Event ->, event : Event) : Nil
      handler.call(event)
    rescue ex
      Log.error(exception: ex) { "IMAP event callback failed" }
    end

    private def shutdown(error : Exception) : Nil
      pending = @lock.synchronize do
        @closed = true
        @pending.tap { @pending = nil }
      end
      @connection.close
      reported = if @closing
                   nil
                 elsif error.is_a?(ConnectionError) && (bye = @bye)
                   ConnectionError.new("Server closed the connection: #{bye}", cause: error)
                 else
                   error
                 end
      publish(Event::Disconnected.new(reported))
      pending.try &.channel.send(reported || ConnectionError.new("Connection closed"))
      @reader_done.close
    end

    private def update_capabilities(response : Response) : Nil
      data = case response
             when Untagged
               response.name == "CAPABILITY" ? response.data : response.code.try { |code| code.data if code.name == "CAPABILITY" }
             when Tagged
               response.code.try { |code| code.data if code.name == "CAPABILITY" }
             end
      @capabilities = data.compact_map(&.as?(String).try(&.upcase)) if data
    end

    # Checks a LOGIN/AUTHENTICATE result and refreshes the capabilities.
    private def authenticated(untagged : Array(Untagged), tagged : Tagged) : Nil
      raise AuthenticationError.new("Authentication failed: #{tagged.text}") if tagged.status.no?
      raise CommandError.new(tagged) unless tagged.ok?
      fresh = tagged.code.try(&.name) == "CAPABILITY" || untagged.any?(&.name.==("CAPABILITY"))
      @capabilities = nil unless fresh
    end

    private def decode_challenge(text : String) : String
      Base64.decode_string(text)
    rescue Base64::Error
      text
    end

    private def open_mailbox(command : String, mailbox : String, condstore : Bool, qresync : QResync?) : MailboxStatus
      @mutex.synchronize do
        enable("QRESYNC") if qresync && !@enabled.includes?("QRESYNC")
        untagged, tagged = run do |encoder|
          encoder.atom(command).mailbox(mailbox)
          if qresync
            encoder.list do
              encoder.atom("QRESYNC").list do
                encoder.number(qresync.uid_validity).number(qresync.modseq)
                qresync.known_uids.try { |uids| encoder.sequence_set(uids) }
              end
            end
          elsif condstore
            encoder.list(&.atom("CONDSTORE"))
          end
        end
        MailboxStatus.from_select(mailbox, untagged, tagged)
      end
    end

    private def fetch_command(command : String, set : SequenceSet, items : String | Array(String),
                              changed_since : UInt64?) : Array(FetchResult)
      untagged, _ = run do |encoder|
        encoder.atom(command).sequence_set(set)
        if items.is_a?(String)
          encoder.atom(items)
        else
          encoder.list { items.each { |item| encoder.atom(item) } }
        end
        encoder.list { encoder.atom("CHANGEDSINCE").number(changed_since) } if changed_since
      end
      merge_fetch(untagged)
    end

    # Merges FETCH responses for the same message (some servers split them).
    private def merge_fetch(untagged : Array(Untagged)) : Array(FetchResult)
      merged = {} of UInt32 => Hash(String, Value)
      untagged.each do |response|
        next unless response.name == "FETCH" && (seq = response.number)
        (merged[seq] ||= {} of String => Value).merge!(FetchResult.items(response))
      end
      merged.map { |seq, items| FetchResult.new(seq, items) }
    end

    private def io_size(io : IO) : Int64
      case io
      when IO::Memory, File then (io.size - io.pos).to_i64
      else                       raise ArgumentError.new("APPEND from #{io.class} needs size:")
      end
    end

    private def non_ascii?(value : String) : Bool
      !value.ascii_only?
    end

    private def non_ascii?(value : Array) : Bool
      value.any? { |item| non_ascii?(item) }
    end

    private def non_ascii?(value) : Bool
      false
    end

    private def utf8? : Bool
      @enabled.includes?("UTF8=ACCEPT") || @enabled.includes?("UTF8=ONLY")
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
      @mutex.synchronize do
        encoder = Encoder.new(utf8?)
        yield encoder
        parts = encoder.parts
        literal_plus = literal_minus = false
        if parts.any?(Encoder::Literal)
          literal_plus = capable?("LITERAL+")
          literal_minus = capable?("LITERAL-")
        end
        pending = begin_command(next_tag)
        begin
          tagged = transmit(pending, parts, sensitive, literal_plus, literal_minus) || wait_tagged(pending)
          {pending.untagged, tagged}
        ensure
          end_command(pending)
        end
      end
    end

    # Writes the command. Returns the tagged response if the server rejected the
    # command while the client waited to send a literal.
    private def transmit(pending : Pending, parts : Array(String | Encoder::Literal), sensitive : Bool,
                         literal_plus : Bool, literal_minus : Bool) : Tagged?
      parts.each_with_index do |part, index|
        case part
        in String
          text = index == 0 ? "#{pending.tag} #{part}" : part
          text += "\r\n" if index == parts.size - 1
          @connection.write(text, sensitive: sensitive)
        in Encoder::Literal
          prefix, sync = Encoder.literal_prefix(part, literal_plus, literal_minus)
          @connection.write(prefix, sensitive: sensitive)
          if sync
            @connection.flush
            response = receive(pending)
            return response if response.is_a?(Tagged)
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
      @lock.synchronize do
        raise ConnectionError.new("Connection is closed") if @closed
        @pending = pending
      end
      pending
    end

    private def end_command(pending : Pending) : Nil
      @lock.synchronize { @pending = nil if @pending.same?(pending) }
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
        @connection.write("#{pending.tag} IDLE\r\n")
        @connection.flush
        response = receive(pending)
        if response.is_a?(Tagged)
          raise CommandError.new(response) unless response.ok?
          return false
        end
        reissue = loop do
          select
          when @done.receive
            break false
          when message = pending.channel.receive
            raise message if message.is_a?(Exception)
            if message.is_a?(Tagged) # the server ended IDLE
              raise CommandError.new(message) unless message.ok?
              return false
            end
          when timeout(@idle_interval)
            break true
          end
        end
        @connection.write("DONE\r\n")
        @connection.flush
        tagged = wait_tagged(pending)
        raise CommandError.new(tagged) unless tagged.ok?
        reissue
      ensure
        end_command(pending)
      end
    end
  end
end
