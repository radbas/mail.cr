require "./charset"
require "./encoded_word"
require "./encoding"

module Radbas::Mail::MIME
  # An ordered, case-insensitive, multi-valued list of header fields.
  #
  # Values are stored unfolded and undecoded (encoded words stay encoded); typed,
  # decoded access is provided by `Part` and `Message`.
  class Headers
    include Enumerable({String, String})

    # Preferred maximum line length when folding (RFC 5322 §2.1.1).
    LINE_LENGTH = 78

    # Hard maximum line length (RFC 5322 §2.1.1).
    MAX_LINE_LENGTH = 998

    # RFC 2045 tspecials plus space and controls: characters that force a quoted string.
    TSPECIALS = "()<>@,;:\\\"/[]?= \t"

    # Longest parameter value (or RFC 2231 continuation) written on its own.
    MAX_PARAMETER_LENGTH = 60

    # Characters left unescaped in RFC 2231 values (attribute-char).
    private ATTRIBUTE_CHARS = "!#$&+-.^_`|~"

    # One `name*n*=value` piece of an RFC 2231 parameter.
    private record Segment, index : Int32, encoded : Bool, value : String

    def initialize
      @fields = [] of {String, String}
    end

    # Parses a header block. Folded lines are unfolded, CRLF and bare LF are accepted and
    # lines that are not fields are skipped with a warning.
    def self.parse(text : String, warnings : Array(String)? = nil) : Headers
      headers = new
      text.each_line(chomp: true) do |line|
        next if line.empty?
        if line[0].in?(' ', '\t')
          if headers.empty?
            warnings.try &.<< "continuation line without field: #{line.strip}"
          else
            headers.append_to_last(line)
          end
        elsif colon = line.index(':')
          headers.add(line[0, colon].strip, line[colon + 1..].strip)
        else
          warnings.try &.<< "header line without colon: #{line}"
        end
      end
      headers
    end

    # The first value of field *name*, or `nil`.
    def []?(name : String) : String?
      @fields.find { |field| same?(field[0], name) }.try &.[1]
    end

    # The first value of field *name*. Raises `KeyError` if it is missing.
    def [](name : String) : String
      self[name]? || raise KeyError.new("Missing header: #{name}")
    end

    # Replaces all fields *name* with one field, at the position of the first one.
    def []=(name : String, value : String) : String
      if index = @fields.index { |field| same?(field[0], name) }
        delete(name)
        @fields.insert(index, {name, value})
      else
        @fields << {name, value}
      end
      value
    end

    # Appends a field, keeping existing fields with the same name.
    def add(name : String, value : String) : self
      @fields << {name, value}
      self
    end

    # Removes all fields *name*.
    def delete(name : String) : Nil
      @fields.reject! { |field| same?(field[0], name) }
    end

    # All values of field *name*, in order.
    def all(name : String) : Array(String)
      @fields.compact_map { |field| field[1] if same?(field[0], name) }
    end

    def has_key?(name : String) : Bool
      @fields.any? { |field| same?(field[0], name) }
    end

    # Yields each `{name, value}` pair in order.
    def each(& : {String, String} ->) : Nil
      @fields.each { |field| yield field }
    end

    def size : Int32
      @fields.size
    end

    def empty? : Bool
      @fields.empty?
    end

    # Writes all fields, folded, with CRLF line endings.
    def to_s(io : IO) : Nil
      write(io)
    end

    # Writes all fields except those named in *except* (case-insensitive).
    def write(io : IO, except : Enumerable(String) = [] of String) : Nil
      @fields.each do |name, value|
        next if except.any? { |skip| same?(skip, name) }
        io << Headers.fold("#{name}: #{value.gsub(/[\r\n]+/, ' ')}") << "\r\n"
      end
    end

    # Folds a header line at whitespace so that lines stay within 78 characters where
    # possible. Encoded words contain no whitespace, so they are never split. Lines that
    # would still exceed the hard limit of 998 characters are broken anyway.
    def self.fold(line : String) : String
      return line if line.size <= LINE_LENGTH
      lines = [] of String
      minimum = (line.index(':') || 0) + 2
      while line.size > LINE_LENGTH
        cut = fold_point(line, minimum)
        break unless cut
        lines << line[0, cut]
        line = line[cut..]
        minimum = 1
      end
      lines << line
      lines.join("\r\n") { |folded| hard_wrap(folded) }
    end

    # Breaks a line that exceeds `MAX_LINE_LENGTH` even though it has no whitespace.
    private def self.hard_wrap(line : String) : String
      return line if line.size <= MAX_LINE_LENGTH
      line.scan(/.{1,#{MAX_LINE_LENGTH - 1}}/).join("\r\n ", &.[0])
    end

    # The last whitespace within the line length, else the first one after it; never one
    # that would leave a whitespace-only line.
    private def self.fold_point(line : String, minimum : Int32) : Int32?
      first = line.index(/[^ \t]/) || return
      minimum = Math.max(minimum, first + 1)
      LINE_LENGTH.downto(minimum) { |i| return i if line[i].in?(' ', '\t') }
      line.index(/[ \t]/, Math.max(minimum, LINE_LENGTH + 1))
    end

    # Splits a structured value like `text/plain; charset="utf-8"` into its main value
    # and lowercased parameters. RFC 2231 continuations and charsets
    # (`filename*0*=utf-8''…`) and RFC 2047 encoded words in values are decoded.
    def self.parse_parameters(value : String, warnings : Array(String)? = nil) : {String, Hash(String, String)}
      items = split_unquoted(value, ';')
      main = items.shift.strip
      plain = {} of String => String
      extended = {} of String => Array(Segment)
      items.each do |item|
        name, eq, raw = item.partition('=')
        name = name.strip.downcase
        next if name.empty? || eq.empty?
        value = unquote(raw.strip)
        if match = name.match(/\A([^*]+)\*(\d+)?(\*)?\z/)
          # `name*` is one encoded value; `name*n` a continuation, encoded if `name*n*`.
          index = match[2]?
          segment = Segment.new(
            index: index.try(&.to_i) || 0,
            encoded: index.nil? || !match[3]?.nil?,
            value: value,
          )
          (extended[match[1]] ||= [] of Segment) << segment
        else
          plain[name] ||= EncodedWord.decode(value, warnings)
        end
      end
      extended.each { |name, segments| plain[name] = join_rfc2231(segments, warnings) }
      {main, plain}
    end

    # Builds a structured value from *main* and parameters. Values are sent as tokens or
    # quoted strings when they are short ASCII, otherwise as RFC 2231 UTF-8 (with
    # continuations for long values).
    def self.format_parameters(main : String, parameters : Hash(String, String) | Array({String, String})) : String
      String.build do |io|
        io << main
        parameters.each do |name, value|
          io << ";"
          format_parameter(
            io,
            name,
            value,
          )
        end
      end
    end

    private def self.format_parameter(
      io : IO,
      name : String,
      value : String,
    ) : Nil
      io << ' '
      if simple_parameter?(value)
        io << name << '=' << token_or_quoted(value)
      else
        format_rfc2231(
          io,
          name,
          value,
        )
      end
    end

    # Short printable ASCII, sent as a token or quoted string.
    private def self.simple_parameter?(value : String) : Bool
      value.ascii_only? && value.size <= MAX_PARAMETER_LENGTH && value.each_char.none?(&.ascii_control?)
    end

    private def self.token_or_quoted(value : String) : String
      return value if !value.empty? && value.each_char.none? { |char| TSPECIALS.includes?(char) }
      %("#{value.gsub(/(["\\])/, "\\\\\\1")}")
    end

    # Writes `name*=utf-8''...`, split into `name*0*=`, `name*1*=`... continuations of at
    # most `MAX_PARAMETER_LENGTH` characters when long.
    private def self.format_rfc2231(
      io : IO,
      name : String,
      value : String,
    ) : Nil
      encoded = "utf-8''" + percent_encode(value)
      if encoded.size <= MAX_PARAMETER_LENGTH
        io << name << "*=" << encoded
        return
      end
      continuations(encoded).each_with_index do |chunk, i|
        io << "; " if i > 0
        io << name << '*' << i << "*=" << chunk
      end
    end

    # Splits a percent-encoded value into chunks without breaking a `%XX` escape.
    private def self.continuations(encoded : String) : Array(String)
      chunks = [""]
      encoded.scan(/%[0-9A-F]{2}|./) do |match|
        chunks << "" if chunks[-1].size + match[0].size > MAX_PARAMETER_LENGTH
        chunks[-1] += match[0]
      end
      chunks
    end

    private def self.percent_encode(value : String) : String
      String.build do |io|
        value.each_byte do |byte|
          char = byte.unsafe_chr
          if char.ascii_alphanumeric? || ATTRIBUTE_CHARS.includes?(char)
            io << char
          else
            io << '%'
            Encoding.write_hex(io, byte)
          end
        end
      end
    end

    # Joins the segments in order and decodes them. The first encoded segment may start
    # with `charset'language'`.
    private def self.join_rfc2231(segments : Array(Segment), warnings : Array(String)?) : String
      charset = nil
      bytes = IO::Memory.new
      segments.sort_by!(&.index).each do |segment|
        value = segment.value
        unless segment.encoded
          bytes << value
          next
        end
        if segment.index == 0 && (parts = value.split('\'', 3)).size == 3
          charset = parts[0]
          value = parts[2]
        end
        bytes.write(percent_decode(value))
      end
      Charset.decode(
        bytes.to_slice,
        charset,
        warnings,
      )
    end

    private def self.percent_decode(raw : String) : Bytes
      io = IO::Memory.new
      bytes = raw.to_slice
      i = 0
      while i < bytes.size
        if bytes[i] == '%'.ord && (decoded = Encoding.hex_byte(bytes, i + 1))
          io.write_byte(decoded)
          i += 3
        else
          io.write_byte(bytes[i])
          i += 1
        end
      end
      io.to_slice
    end

    # Splits *value* at *separator*, ignoring separators inside quoted strings.
    protected def self.split_unquoted(value : String, separator : Char) : Array(String)
      items = [] of String
      current = String::Builder.new
      quoted = false
      escaped = false
      value.each_char do |char|
        if escaped
          escaped = false
        elsif char == '\\' && quoted
          escaped = true
        elsif char == '"'
          quoted = !quoted
        elsif char == separator && !quoted
          items << current.to_s
          current = String::Builder.new
          next
        end
        current << char
      end
      items << current.to_s
    end

    # Removes surrounding double quotes and backslash escapes; tolerates a missing
    # closing quote.
    protected def self.unquote(value : String) : String
      return value unless value.starts_with?('"')
      inner = value[1..]
      inner = inner[0..-2] if inner.ends_with?('"') && !inner.ends_with?("\\\"")
      inner.gsub(/\\(["\\])/, "\\1")
    end

    protected def append_to_last(line : String) : Nil
      name, value = @fields[-1]
      @fields[-1] = {name, value.empty? ? line.lstrip : value + line}
    end

    private def same?(a : String, b : String) : Bool
      a.compare(b, case_insensitive: true) == 0
    end
  end
end
