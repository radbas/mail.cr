require "base64"
require "openssl"
require "../error"
require "../log"
require "../transport/connection"
require "../sasl/mechanism"
require "./response"
require "./parser"
require "./encoder"
require "./decode"
require "./flags"
require "./sequence_set"
require "./mailbox"
require "./mailbox_status"
require "./fetch_result"
require "./uidplus"
require "./namespace"
require "./event"
require "./session"

module Radbas::Mail::IMAP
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
  # Thread safety: a client may be shared by fibers on different threads (`-Dpreview_mt`
  # or a parallel execution context). State shared with the reader fiber is guarded by a
  # lock. Callbacks may run on another thread than the fiber that registered them.
  #
  # Message commands are UID-based; `#fetch` is the only sequence-number command.
  #
  # The protocol machinery (reader fiber, command transmission, IDLE loop) is in
  # `session.cr`.
  class Client
    # Read timeout used by `.open`. The server may stay silent during IDLE for up to
    # `idle_interval`, so this must be longer than that.
    DEFAULT_READ_TIMEOUT = 31.minutes

    # How long `#close` waits for the reader fiber to stop.
    CLOSE_TIMEOUT = 5.seconds

    # IDLE is re-issued after this long (RFC 2177 recommends less than 29 minutes).
    property idle_interval : Time::Span = 25.minutes

    getter connection : Transport::Connection

    # The server greeting (`* OK ...` or `* PREAUTH ...`).
    getter greeting : Untagged

    # Serializes public commands; reentrant so that commands can build on each other.
    @command_mutex = Mutex.new(:reentrant)
    # Guards the state shared with the reader fiber (`@pending`, `@closed`, `@closing`,
    # `@capabilities`, `@enabled`, `@handlers`, `@idle_handler`, `@idling`). Never held
    # while waiting for I/O or calling user code.
    @state_lock = Mutex.new
    @pending : Pending?
    @tag = 0
    @capabilities : Array(String)?
    @enabled = Set(String).new
    @handlers = [] of Event ->
    @idle_handler : (Event ->)?
    @idling = false
    @idle_done = Channel(Nil).new(1)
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
    def self.open(
      host : String,
      port : Int32? = nil,
      tls : Transport::TLS = Transport::TLS::Implicit,
      tls_context : OpenSSL::SSL::Context::Client? = nil,
      connect_timeout : Time::Span? = 30.seconds,
      read_timeout : Time::Span? = DEFAULT_READ_TIMEOUT,
    ) : self
      port ||= tls.implicit? ? 993 : 143
      connection = Transport::Connection.open(
        host,
        port,
        tls: tls,
        connect_timeout: connect_timeout,
        read_timeout: read_timeout,
        tls_context: tls_context,
      )
      new(
        connection,
        starttls: tls.start_tls?,
        tls_context: tls_context,
      )
    end

    # Like `.open`, yields the client and logs out and closes it afterwards.
    def self.open(
      host : String,
      port : Int32? = nil,
      tls : Transport::TLS = Transport::TLS::Implicit,
      tls_context : OpenSSL::SSL::Context::Client? = nil,
      connect_timeout : Time::Span? = 30.seconds,
      read_timeout : Time::Span? = DEFAULT_READ_TIMEOUT,
      &
    )
      client = open(
        host,
        port,
        tls: tls,
        tls_context: tls_context,
        connect_timeout: connect_timeout,
        read_timeout: read_timeout,
      )
      begin
        yield client
      ensure
        client.logout
      end
    end

    # Starts a session on an open connection: reads the greeting, optionally performs
    # STARTTLS, then starts the reader fiber.
    def initialize(
      @connection : Transport::Connection,
      starttls : Bool = false,
      tls_context : OpenSSL::SSL::Context::Client? = nil,
    )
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
      # Copy-on-write, so that `#publish` can iterate a snapshot without the lock.
      @state_lock.synchronize { @handlers = @handlers + [block] }
    end

    def closed? : Bool
      @state_lock.synchronize { @closed }
    end

    # The server capabilities, uppercased. Cached; refreshed after authentication.
    def capabilities : Array(String)
      @command_mutex.synchronize do
        run(&.atom("CAPABILITY")) unless @state_lock.synchronize { @capabilities }
        @state_lock.synchronize { @capabilities ||= [] of String }
      end
    end

    def capable?(capability : String) : Bool
      capabilities.includes?(capability.upcase)
    end

    # Extensions enabled with `#enable`, uppercased.
    def enabled : Set(String)
      @state_lock.synchronize { @enabled.dup }
    end

    # ENABLE (RFC 5161), for example `enable("QRESYNC")` or `enable("UTF8=ACCEPT")`.
    # Returns the capabilities the server enabled. With UTF8=ACCEPT mailbox names are
    # sent and decoded as UTF-8.
    def enable(*capabilities : String) : Array(String)
      untagged, _ = run do |encoder|
        encoder.atom("ENABLE")
        capabilities.each { |capability| encoder.atom(capability) }
      end
      enabled = responses(untagged, "ENABLED").flat_map { |response| Decode.strings(response.data) }
      @state_lock.synchronize { enabled.each { |capability| @enabled << capability.upcase } }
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
      responses(untagged, "ID").each do |response|
        Decode.list(response.data[0]?).each_slice(2) do |pair|
          Decode.str(pair[0]).try { |key| result[key] = Decode.str(pair[1]?) }
        end
      end
      result
    end

    # LOGIN. Credentials are redacted in the log. Raises `AuthenticationError` if the
    # server rejects them or advertises LOGINDISABLED.
    def login(username : String, password : String) : Nil
      @command_mutex.synchronize do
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
      @command_mutex.synchronize do
        initial = mechanism.initial_response
        inline = !initial.nil? && capable?("SASL-IR")
        # Without SASL-IR the initial response answers the first (empty) challenge.
        unsent = inline ? nil : initial
        pending = begin_command(next_tag)
        begin
          command = authenticate_command(
            pending.tag,
            mechanism,
            inline ? initial : nil,
          )
          send_line(command, sensitive: inline)
          tagged = loop do
            response = receive(pending)
            break response if response.is_a?(Tagged)
            answer = unsent || mechanism.respond(decode_challenge(response.text))
            unsent = nil
            send_line(Base64.strict_encode(answer), sensitive: true)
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
      @state_lock.synchronize { @closing = true }
      begin
        run(&.atom("LOGOUT"))
      rescue Error
      end
      close
    end

    # Closes the connection without LOGOUT and waits briefly for the reader to stop.
    def close : Nil
      @state_lock.synchronize { @closing = true }
      @connection.close
      return if Fiber.current == @reader
      select
      when @reader_done.receive?
      when timeout(CLOSE_TIMEOUT)
      end
    end

    # NAMESPACE (RFC 2342).
    def namespace : Namespaces
      untagged, _ = run(&.atom("NAMESPACE"))
      Namespaces.from(required_response(untagged, "NAMESPACE"))
    end

    # NOOP; lets the server report pending changes as events.
    def noop : Nil
      run(&.atom("NOOP"))
    end

    # LIST. Returns the mailboxes with their attributes, including SPECIAL-USE roles.
    def list(reference : String = "", pattern : String = "*") : Array(Mailbox)
      untagged, _ = run { |encoder| encoder.atom("LIST").mailbox(reference).mailbox(pattern) }
      responses(untagged, "LIST").map { |response| Mailbox.from(response, utf8?) }
    end

    # SELECT. `condstore` adds the CONDSTORE parameter; `qresync` the QRESYNC
    # parameter (QRESYNC is enabled first if needed). With QRESYNC the server reports
    # expunged and changed messages as `Event::Vanished` and `Event::FlagsChanged`.
    def select(
      mailbox : String,
      condstore : Bool = false,
      qresync : QResync? = nil,
    ) : MailboxStatus
      open_mailbox(
        "SELECT",
        mailbox,
        condstore,
        qresync,
      )
    end

    # EXAMINE: like `#select`, but read-only.
    def examine(
      mailbox : String,
      condstore : Bool = false,
      qresync : QResync? = nil,
    ) : MailboxStatus
      open_mailbox(
        "EXAMINE",
        mailbox,
        condstore,
        qresync,
      )
    end

    # STATUS of a mailbox that need not be selected.
    def status(mailbox : String, items : Array(String) = %w[MESSAGES UIDNEXT UIDVALIDITY UNSEEN]) : MailboxStatus
      untagged, _ = run do |encoder|
        encoder.atom("STATUS").mailbox(mailbox).list { items.each { |item| encoder.atom(item) } }
      end
      MailboxStatus.from_status(mailbox, required_response(untagged, "STATUS"))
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
      responses(untagged, "SEARCH").flat_map do |response|
        Decode.strings(response.data).compact_map(&.to_u32?)
      end
    end

    # UID FETCH. `set` is a `SequenceSet`, UID, range, array of UIDs or set string;
    # `items` a raw item string (`"(FLAGS ENVELOPE)"`) or an array of items.
    # `changed_since` adds the CONDSTORE CHANGEDSINCE modifier.
    # Responses for the same message are merged; unsolicited FETCH responses without
    # UID are left out (they still arrive as events).
    def uid_fetch(
      set,
      items : String | Array(String),
      changed_since : UInt64? = nil,
    ) : Array(FetchResult)
      results = fetch_command(
        "UID FETCH",
        SequenceSet.new(set),
        items,
        changed_since,
      )
      results.select(&.uid)
    end

    # Sequence-number FETCH (the only command addressing messages by sequence number).
    def fetch(set, items : String | Array(String)) : Array(FetchResult)
      fetch_command(
        "FETCH",
        SequenceSet.new(set),
        items,
        nil,
      )
    end

    # Streams one section (`BODY.PEEK[section]`, or `BINARY.PEEK[section]` with
    # `binary`, which decodes the transfer encoding on the server) of one message into
    # `to` without buffering it. `partial` is `{offset, length}` or a range of octets.
    #
    # Returns the bytes written, or `nil` if the server returned no such message.
    # An error writing to `to` closes the connection, because the literal cannot be
    # skipped.
    def uid_fetch_section(
      uid : Int,
      section : String,
      to io : IO,
      partial : Tuple(Int, Int) | Range(Int32, Int32)? = nil,
      binary : Bool = false,
    ) : Int64?
      raise ArgumentError.new("Invalid section: #{section.inspect}") if section.includes?(']')
      name = binary ? "BINARY" : "BODY"
      item = "#{name}.PEEK[#{section}]#{partial_suffix(partial)}"
      sink = Parser::Sink.new("#{name}[#{section}]", io)
      @command_mutex.synchronize do
        @parser.sink = sink
        begin
          run(&.atom("UID FETCH").number(uid).atom(item))
        ensure
          @parser.sink = nil
        end
      end
      sink.found? ? sink.written : nil
    end

    # UID STORE. `silent` uses `FLAGS.SILENT`; `unchanged_since` adds the CONDSTORE
    # UNCHANGEDSINCE modifier, and UIDs that failed it are returned in `modified`.
    def uid_store(
      set,
      flags : Enumerable(String),
      mode : StoreMode = StoreMode::Add,
      unchanged_since : UInt64? = nil,
      silent : Bool = true,
    ) : StoreResult
      item = "#{mode.prefix}FLAGS#{silent ? ".SILENT" : ""}"
      untagged, tagged = run do |encoder|
        encoder.atom("UID STORE").sequence_set(SequenceSet.new(set))
        encoder.list { encoder.atom("UNCHANGEDSINCE").number(unchanged_since) } if unchanged_since
        encoder.atom(item).flags(flags)
      end
      StoreResult.new(merge_fetch(untagged).select(&.uid), modified_uids(tagged))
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
      @command_mutex.synchronize do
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
    def append(
      mailbox : String,
      message : String | Bytes | IO,
      flags : Enumerable(String)? = nil,
      date : Time? = nil,
      size : Int? = nil,
      binary : Bool = false,
    ) : AppendUID?
      @command_mutex.synchronize do
        raise Error.new("Server does not support BINARY") if binary && !capable?("BINARY")
        data, length = literal_source(message, size)
        _, tagged = run do |encoder|
          encoder.atom("APPEND").mailbox(mailbox)
          encoder.flags(flags) if flags
          encoder.date_time(date) if date
          encoder.literal(
            data,
            length,
            binary,
          )
        end
        AppendUID.from(tagged.code)
      end
    end

    # IDLE (RFC 2177). Blocks until `#done` is called (from another fiber or from the
    # block) or the server ends it. Meanwhile changes arrive as events, at the
    # `#on_event` callbacks and the block, both on the reader fiber. IDLE is re-issued
    # every `idle_interval`.
    def idle(&block : Event ->) : Nil
      @command_mutex.synchronize do
        @state_lock.synchronize do
          @idle_handler = block
          @idling = true
        end
        begin
          while idle_once
          end
        ensure
          # Under the lock, so that a concurrent `#done` cannot leave a stale signal.
          @state_lock.synchronize do
            @idling = false
            @idle_handler = nil
            discard_idle_done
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
      @state_lock.synchronize do
        next unless @idling
        select
        when @idle_done.send(nil)
        else
        end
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

    # The untagged responses named *name*.
    private def responses(untagged : Array(Untagged), name : String) : Array(Untagged)
      untagged.select(&.name.==(name))
    end

    # The first untagged response named *name*; raises `ProtocolError` if there is none.
    private def required_response(untagged : Array(Untagged), name : String) : Untagged
      untagged.find(&.name.==(name)) || raise ProtocolError.new("No #{name} response")
    end

    # `AUTHENTICATE name`, with the SASL-IR initial response if given (`=` when empty).
    private def authenticate_command(
      tag : String,
      mechanism : SASL::Mechanism,
      initial : String?,
    ) : String
      command = "#{tag} AUTHENTICATE #{mechanism.name}"
      return command unless initial
      "#{command} #{initial.empty? ? "=" : Base64.strict_encode(initial)}"
    end

    private def decode_challenge(text : String) : String
      Base64.decode_string(text)
    rescue Base64::Error
      text
    end

    # Checks a LOGIN/AUTHENTICATE result and refreshes the capabilities.
    private def authenticated(untagged : Array(Untagged), tagged : Tagged) : Nil
      raise AuthenticationError.new("Authentication failed: #{tagged.text}") if tagged.status.no?
      raise CommandError.new(tagged) unless tagged.ok?
      fresh = tagged.code.try(&.name) == "CAPABILITY" || untagged.any?(&.name.==("CAPABILITY"))
      @state_lock.synchronize { @capabilities = nil } unless fresh
    end

    private def open_mailbox(
      command : String,
      mailbox : String,
      condstore : Bool,
      qresync : QResync?,
    ) : MailboxStatus
      @command_mutex.synchronize do
        enable("QRESYNC") if qresync && !enabled?("QRESYNC")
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
        MailboxStatus.from_select(
          mailbox,
          untagged,
          tagged,
        )
      end
    end

    private def fetch_command(
      command : String,
      set : SequenceSet,
      items : String | Array(String),
      changed_since : UInt64?,
    ) : Array(FetchResult)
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

    # The `<offset.length>` suffix of a partial FETCH, or an empty string.
    private def partial_suffix(partial : Tuple(Int, Int) | Range(Int32, Int32)?) : String
      case partial
      in Tuple then "<#{partial[0]}.#{partial[1]}>"
      in Range
        stop = partial.excludes_end? ? partial.end : partial.end + 1
        "<#{partial.begin}.#{stop - partial.begin}>"
      in Nil then ""
      end
    end

    # The UIDs of a `[MODIFIED set]` code (CONDSTORE), or none.
    private def modified_uids(tagged : Tagged) : Array(UInt32)
      code = tagged.code
      return [] of UInt32 unless code && code.name == "MODIFIED"
      Decode.str(code.data[0]?).try { |set| SequenceSet.new(set).to_a } || [] of UInt32
    end

    # The APPEND message as literal data, with its size.
    private def literal_source(message : String | Bytes | IO, size : Int?) : {Bytes | IO, Int64}
      case message
      in String then {message.to_slice, message.bytesize.to_i64}
      in Bytes  then {message, message.size.to_i64}
      in IO     then {message, (size || io_size(message)).to_i64}
      end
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
      @state_lock.synchronize { @enabled.includes?("UTF8=ACCEPT") || @enabled.includes?("UTF8=ONLY") }
    end

    private def enabled?(capability : String) : Bool
      @state_lock.synchronize { @enabled.includes?(capability) }
    end
  end
end
