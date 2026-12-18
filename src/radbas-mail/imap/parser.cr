require "../error"
require "../transport/connection"
require "./response"

module Radbas::Mail::IMAP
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
    STRUCTURED_CODES = %w[
      APPENDUID BADCHARSET CAPABILITY COPYUID HIGHESTMODSEQ MODIFIED PERMANENTFLAGS
      UIDNEXT UIDVALIDITY UNSEEN
    ]

    STATUS_NAMES = %w[OK NO BAD PREAUTH BYE]

    # Bytes of the offending line quoted in error messages.
    private ERROR_EXCERPT = 200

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
      Tagged.new(
        tag,
        Status.parse(status),
        code,
        text,
      )
    end

    private def untagged : Untagged
      return numbered_untagged if peek.try &.ascii_number?
      name = atom.upcase
      return Untagged.new(name, data: values) unless name.in?(STATUS_NAMES)
      code, text = resp_text
      Untagged.new(
        name,
        code: code,
        text: text,
      )
    end

    # `* 23 EXISTS`, `* 5 FETCH (...)` and other responses led by a number.
    private def numbered_untagged : Untagged
      number = atom.to_u32? || raise error("Invalid number")
      expect ' '
      name = atom.upcase
      if name == "FETCH"
        expect ' '
        data = [fetch_items] of Value
        skip_spaces
        raise error("Unexpected data after FETCH") unless eol?
      else
        data = values
      end
      Untagged.new(
        name,
        number,
        data,
      )
    end

    # The optional `[code]` and the text after a status.
    private def resp_text : {ResponseCode?, String}
      return {nil, ""} if eol?
      expect ' '
      code = response_code if peek == '['
      {code, rest}
    end

    private def response_code : ResponseCode
      expect '['
      @in_code = true
      name = atom.upcase
      data = [] of Value
      if peek == ' '
        @pos += 1
        data = name.in?(STRUCTURED_CODES) ? values(stop: ']') : [raw_code_text] of Value
      end
      @in_code = false
      expect ']'
      @pos += 1 if peek == ' '
      ResponseCode.new(name, data)
    end

    # The text of an unstructured response code, up to `]`.
    private def raw_code_text : String
      start = @pos
      until eol? || peek == ']'
        @pos += 1
      end
      String.new(@line[start, @pos - start])
    end

    # Values up to the end of the response, or up to *stop*.
    private def values(stop : Char? = nil) : Array(Value)
      result = [] of Value
      loop do
        skip_spaces
        break if eol? || peek == stop
        result << value
      end
      result
    end

    private def value : Value
      case peek
      when '('      then list
      when '"'      then quoted
      when '{', '~' then literal || atom
      when ')'      then raise error("Unexpected ')'")
      else               nil_or_atom
      end
    end

    private def list : Array(Value)
      items = [] of Value
      each_list_element("list") { items << value }
      items
    end

    # The parenthesized FETCH item list. Names are uppercased; the item matching the
    # sink (if any) is streamed instead of buffered.
    private def fetch_items : Array(Value)
      items = [] of Value
      each_list_element("FETCH list") do
        key = atom.upcase
        skip_spaces
        items << key << fetch_item_value(key)
      end
      items
    end

    # Reads a parenthesized list, yielding once per element.
    private def each_list_element(description : String, &) : Nil
      expect '('
      loop do
        skip_spaces
        raise error("Unterminated #{description}") if eol?
        break expect(')') if peek == ')'
        yield
      end
    end

    private def fetch_item_value(key : String) : Value
      sink = @sink
      return value unless sink && Parser.base_key(key) == sink.key
      sink_value(sink)
    end

    private def sink_value(sink : Sink) : Value
      sink.found!
      if size = literal_size
        @connection.copy_bytes(size, sink.io)
        sink.add(size)
        next_line
        return ""
      end
      data = value
      raise error("Unexpected list for #{sink.key}") if data.is_a?(Array)
      return unless data
      sink.io.write(data.to_slice)
      sink.add(data.bytesize)
      ""
    end

    # A literal string, or `nil` if the current token is not a literal.
    private def literal : String?
      return unless size = literal_size
      data = String.new(@connection.read_bytes(size))
      next_line
      data
    end

    # Parses a literal header (`{n}` or `~{n}`) at the end of the line and returns its
    # size, or `nil` if the current token is not a literal.
    private def literal_size : Int32?
      start = @pos
      @pos += 1 if peek == '~'
      unless peek == '{'
        @pos = start
        return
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

    private def nil_or_atom : String?
      text = atom
      text.compare("NIL", case_insensitive: true) == 0 ? nil : text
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
        elsif atom_end?(byte)
          break
        else
          @pos += 1
        end
      end
      raise error("Unexpected character") if @pos == start
      String.new(@line[start, @pos - start])
    end

    private def atom_end?(byte : UInt8) : Bool
      return true if byte <= 0x20 || byte == 0x7f
      return true if byte.unsafe_chr.in?('(', ')', '"', '{')
      @in_code && byte == ']'.ord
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
      excerpt = String.new(@line[0, Math.min(@line.size, ERROR_EXCERPT)])
      ProtocolError.new("#{message} at byte #{@pos} of #{excerpt.inspect}")
    end
  end
end
