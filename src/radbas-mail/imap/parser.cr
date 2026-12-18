require "../error"
require "../transport/connection"

module Radbas::Mail::IMAP
  # A parsed protocol value: an atom or string (quoted or literal), `nil` for NIL,
  # or a parenthesized list. Numbers are atoms and stay strings.
  alias Value = String | Nil | Array(Value)

  # Completion status of a tagged or untagged status response.
  enum Status
    OK
    NO
    BAD
    PREAUTH
    BYE
  end

  # A response code such as `[UIDNEXT 4392]`. `name` is uppercased; `data` holds the
  # parsed arguments of known codes, or the raw text of unknown codes as one string.
  struct ResponseCode
    getter name : String
    getter data : Array(Value)

    def initialize(@name : String, @data : Array(Value) = [] of Value)
    end

    # The first argument as a number, for codes like UIDNEXT or HIGHESTMODSEQ.
    def number : UInt64?
      @data.first?.as?(String).try &.to_u64?
    end

    def to_s(io : IO) : Nil
      io << '[' << @name
      @data.each { |value| io << ' ' << value.inspect }
      io << ']'
    end
  end

  # Any server response.
  abstract struct Response
  end

  # A tagged completion: `a1 OK [READ-WRITE] SELECT completed`.
  struct Tagged < Response
    getter tag : String
    getter status : Status
    getter code : ResponseCode?
    getter text : String

    def initialize(@tag : String, @status : Status, @code : ResponseCode?, @text : String)
    end

    def ok? : Bool
      @status.ok?
    end
  end

  # An untagged response: `* 23 EXISTS`, `* 5 FETCH (...)`, `* OK [UIDNEXT 5] ...`,
  # `* CAPABILITY ...`, `* LIST (...) "/" INBOX` and so on.
  struct Untagged < Response
    # The uppercased response name, for example `EXISTS`, `FETCH`, `OK` or `LIST`.
    getter name : String
    # The leading number of `* 23 EXISTS` and `* 5 FETCH`.
    getter number : UInt32?
    # The values after the name (empty for status responses).
    getter data : Array(Value)
    # The response code of OK/NO/BAD/PREAUTH/BYE.
    getter code : ResponseCode?
    # The human-readable text of OK/NO/BAD/PREAUTH/BYE.
    getter text : String

    def initialize(@name : String, @number : UInt32? = nil, @data : Array(Value) = [] of Value,
                   @code : ResponseCode? = nil, @text : String = "")
    end
  end

  # A command continuation request: `+ Ready for literal data`. For AUTHENTICATE,
  # `text` is the Base64-encoded challenge.
  struct Continuation < Response
    getter text : String

    def initialize(@text : String)
    end
  end

  # Reads `Response`s from a connection. It is strict: a protocol violation raises
  # `ProtocolError`.
  class Parser
    # Receives the string value of one FETCH item instead of keeping it in memory.
    # Used to stream a message section into an IO (see `Client#uid_fetch_section`).
    class Sink
      # The FETCH item name to capture, for example `BODY[1.2]` (any `<origin>` is ignored).
      getter key : String
      getter io : IO
      # Bytes written to `io`.
      getter written : Int64 = 0
      # Whether a matching item was seen (it may have been NIL).
      getter? found : Bool = false

      def initialize(key : String, @io : IO)
        @key = Parser.base_key(key)
      end

      protected def found! : Nil
        @found = true
      end

      protected def add(count : Int) : Nil
        @written += count
      end
    end

    # Codes whose arguments are parsed as values; all other codes keep their raw text.
    STRUCTURED_CODES = %w(APPENDUID BADCHARSET CAPABILITY COPYUID HIGHESTMODSEQ MODIFIED
      PERMANENTFLAGS UIDNEXT UIDVALIDITY UNSEEN)

    STATUS_NAMES = %w(OK NO BAD PREAUTH BYE)

    # When set, FETCH items whose name matches `sink.key` are written to `sink.io`.
    property sink : Sink?

    @line = Bytes.empty
    @pos = 0
    @in_code = false

    def initialize(@connection : Transport::Connection)
    end

    # Reads the next complete response, including any literals.
    def read : Response
      next_line
      case peek
      when '+'
        @pos += 1
        @pos += 1 if peek == ' '
        Continuation.new(rest)
      when '*'
        @pos += 1
        expect ' '
        untagged
      else
        tagged
      end
    end

    # A FETCH item name without the partial `<origin>` suffix, uppercased.
    def self.base_key(key : String) : String
      key.upcase.sub(/<\d+>\z/, "")
    end

    private def tagged : Tagged
      tag = atom
      raise error("Invalid tag") if tag.includes?(']')
      expect ' '
      status = atom.upcase
      raise error("Invalid status #{status}") unless status.in?("OK", "NO", "BAD")
      code, text = resp_text
      Tagged.new(tag, Status.parse(status), code, text)
    end

    private def untagged : Untagged
      if peek.try &.ascii_number?
        number = atom.to_u32? || raise error("Invalid number")
        expect ' '
        name = atom.upcase
        if name == "FETCH"
          expect ' '
          data = [fetch_items] of Value
          skip_spaces
          raise error("Unexpected data after FETCH") unless eol?
          return Untagged.new(name, number, data)
        end
        Untagged.new(name, number, values)
      else
        name = atom.upcase
        if name.in?(STATUS_NAMES)
          code, text = resp_text
          Untagged.new(name, nil, [] of Value, code, text)
        else
          Untagged.new(name, nil, values)
        end
      end
    end

    private def resp_text : {ResponseCode?, String}
      return {nil, ""} if eol?
      expect ' '
      code = nil
      if peek == '['
        @pos += 1
        @in_code = true
        name = atom.upcase
        data = [] of Value
        if peek == ' '
          @pos += 1
          if name.in?(STRUCTURED_CODES)
            loop do
              skip_spaces
              break if peek == ']' || eol?
              data << value
            end
          else
            start = @pos
            while !eol? && peek != ']'
              @pos += 1
            end
            data << String.new(@line[start, @pos - start])
          end
        end
        @in_code = false
        expect ']'
        @pos += 1 if peek == ' '
        code = ResponseCode.new(name, data)
      end
      {code, rest}
    end

    # Values until the end of the response.
    private def values : Array(Value)
      result = [] of Value
      loop do
        skip_spaces
        break if eol?
        result << value
      end
      result
    end

    # The parenthesized FETCH item list. Names are uppercased; the item matching the
    # sink (if any) is streamed instead of buffered.
    private def fetch_items : Array(Value)
      expect '('
      items = [] of Value
      loop do
        skip_spaces
        raise error("Unterminated FETCH list") if eol?
        if peek == ')'
          @pos += 1
          break
        end
        key = atom.upcase
        skip_spaces
        items << key
        sink = @sink
        items << (sink && Parser.base_key(key) == sink.key ? sink_value(sink) : value)
      end
      items
    end

    private def sink_value(sink : Sink) : Value
      sink.found!
      if (size = literal_size)
        @connection.copy_bytes(size, sink.io)
        sink.add(size)
        next_line
        ""
      else
        data = value
        raise error("Unexpected list for #{sink.key}") if data.is_a?(Array)
        if data
          sink.io.write(data.to_slice)
          sink.add(data.bytesize)
        end
        data.try { "" }
      end
    end

    private def value : Value
      case peek
      when '('
        @pos += 1
        list = [] of Value
        loop do
          skip_spaces
          raise error("Unterminated list") if eol?
          if peek == ')'
            @pos += 1
            break
          end
          list << value
        end
        list
      when '"'
        quoted
      when '{', '~'
        if size = literal_size
          data = String.new(@connection.read_bytes(size))
          next_line
          data
        else
          atom
        end
      when ')'
        raise error("Unexpected ')'")
      else
        text = atom
        text.compare("NIL", case_insensitive: true) == 0 ? nil : text
      end
    end

    # Parses a literal header (`{n}` or `~{n}`) at the end of the line and returns its
    # size, or nil if the current token is not a literal.
    private def literal_size : Int32?
      start = @pos
      @pos += 1 if peek == '~'
      unless peek == '{'
        @pos = start
        return nil
      end
      @pos += 1
      digits = @pos
      while peek.try &.ascii_number?
        @pos += 1
      end
      size = String.new(@line[digits, @pos - digits]).to_i32?
      raise error("Invalid literal") unless size && peek == '}'
      @pos += 1
      raise error("Literal must end the line") unless eol?
      size
    end

    private def quoted : String
      @pos += 1
      buffer = IO::Memory.new
      loop do
        raise error("Unterminated quoted string") if eol?
        byte = @line[@pos]
        @pos += 1
        case byte
        when '"'.ord
          break
        when '\\'.ord
          raise error("Unterminated quoted string") if eol?
          buffer.write_byte(@line[@pos])
          @pos += 1
        else
          buffer.write_byte(byte)
        end
      end
      String.new(buffer.to_slice)
    end

    # An atom. A `[...]` part (section spec, `[Gmail]`) may contain any character
    # except `]`; inside a response code `]` ends the atom.
    private def atom : String
      start = @pos
      until eol?
        byte = @line[@pos]
        if byte == '['.ord
          close = @line.index(']'.ord.to_u8, @pos)
          raise error("Unterminated '['") unless close
          @pos = close + 1
        elsif byte <= 0x20 || byte == 0x7f || byte.chr.in?('(', ')', '"', '{') || (@in_code && byte == ']'.ord)
          break
        else
          @pos += 1
        end
      end
      raise error("Unexpected character") if @pos == start
      String.new(@line[start, @pos - start])
    end

    private def next_line : Nil
      @line = @connection.read_line.to_slice
      @pos = 0
    end

    private def peek : Char?
      eol? ? nil : @line[@pos].unsafe_chr
    end

    private def eol? : Bool
      @pos >= @line.size
    end

    private def expect(char : Char) : Nil
      raise error("Expected #{char.inspect}") unless peek == char
      @pos += 1
    end

    private def skip_spaces : Nil
      while peek == ' '
        @pos += 1
      end
    end

    private def rest : String
      text = String.new(@line[@pos..])
      @pos = @line.size
      text
    end

    private def error(message : String) : ProtocolError
      excerpt = String.new(@line[0, Math.min(@line.size, 200)])
      ProtocolError.new("#{message} at byte #{@pos} of #{excerpt.inspect}")
    end
  end
end
