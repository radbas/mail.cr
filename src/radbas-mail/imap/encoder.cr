require "./types"
require "./utf7"

module Radbas::Mail::IMAP
  # An argument written as-is (no quoting), for flags like `\Seen` or items like
  # `BODY.PEEK[1]` in `Client#command`. CR, LF and NUL are rejected.
  record Atom, value : String

  # Serializes the arguments of one command. Arguments are separated by spaces;
  # the result is a list of text chunks and literals (`#parts`).
  #
  # Strings are written as atoms when possible, else quoted, else as literals
  # (CR/LF, NUL, 8-bit without UTF8=ACCEPT, or longer than `MAX_QUOTED`).
  class Encoder
    # A literal argument; the client writes its `{n}` prefix (see `.literal_prefix`).
    record Literal, data : Bytes | IO, size : Int64, binary : Bool = false

    # Longer strings are sent as literals.
    MAX_QUOTED = 1024

    # Non-synchronizing literals up to this size are allowed with LITERAL- (RFC 7888).
    LITERAL_MINUS_MAX = 4096

    @parts = [] of String | Literal
    @buffer = IO::Memory.new
    @separate = false

    # With `utf8` (UTF8=ACCEPT enabled), 8-bit strings may be quoted and mailbox names
    # are sent as UTF-8 instead of modified UTF-7.
    def initialize(@utf8 : Bool = false)
    end

    # The text chunks and literals. The final chunk lacks the terminating CRLF.
    def parts : Array(String | Literal)
      @parts + [String.new(@buffer.to_slice)] of String | Literal
    end

    # Returns the literal prefix (including CRLF) and whether it is synchronizing,
    # i.e. the client must wait for a `+` continuation before sending the data.
    def self.literal_prefix(literal : Literal, literal_plus : Bool, literal_minus : Bool) : {String, Bool}
      sync = !(literal_plus || (literal_minus && literal.size <= LITERAL_MINUS_MAX))
      {"#{literal.binary ? "~" : ""}{#{literal.size}#{sync ? "" : "+"}}\r\n", sync}
    end

    # Writes raw text. Raises `ArgumentError` on CR, LF, NUL or an empty string.
    def atom(text : String) : self
      if text.empty? || text.each_byte.any? { |byte| byte.in?(0_u8, 10_u8, 13_u8) }
        raise ArgumentError.new("Invalid atom: #{text.inspect}")
      end
      separate << text
      self
    end

    def number(number : Int) : self
      separate << number
      self
    end

    def nil_value : self
      separate << "NIL"
      self
    end

    # An atom if possible, else a quoted string or a literal.
    def astring(text : String) : self
      return atom(text) if Encoder.atom?(text)
      string(text)
    end

    # A quoted string, or a literal if quoting is impossible.
    def string(text : String) : self
      return literal(text.to_slice, text.bytesize.to_i64) unless quotable?(text)
      io = separate << '"'
      text.each_char do |char|
        io << '\\' if char.in?('"', '\\')
        io << char
      end
      io << '"'
      self
    end

    # A literal (`{n}`), or a binary literal (`~{n}`, BINARY extension).
    # An IO must deliver exactly `size` bytes.
    def literal(data : Bytes | IO, size : Int64, binary : Bool = false) : self
      separate
      @parts << String.new(@buffer.to_slice)
      @parts << Literal.new(data, size, binary)
      @buffer = IO::Memory.new
      self
    end

    # A parenthesized list; the block adds its elements.
    def list(& : self ->) : self
      separate << '('
      @separate = false
      yield self
      @buffer << ')'
      @separate = true
      self
    end

    # A mailbox name: modified UTF-7 (or UTF-8 with UTF8=ACCEPT), then astring.
    # INBOX is case-insensitive and always sent as `INBOX`.
    def mailbox(name : String) : self
      return atom("INBOX") if name.compare("INBOX", case_insensitive: true) == 0
      astring(@utf8 ? name : UTF7.encode(name))
    end

    # A flag list such as `(\Seen \Flagged)`.
    def flags(flags : Enumerable(String)) : self
      list do
        flags.each do |flag|
          if flag.empty? || flag.each_char.any? { |char| char.ascii_control? || char.in?(' ', '(', ')', '{', '"', ']') }
            raise ArgumentError.new("Invalid flag: #{flag.inspect}")
          end
          atom(flag)
        end
      end
    end

    def sequence_set(set : SequenceSet) : self
      atom(set.to_s)
    end

    # A date-time for APPEND: `"18-Dec-2026 10:00:00 +0000"`.
    def date_time(time : Time) : self
      separate << time.to_s("\"%d-%b-%Y %H:%M:%S %z\"")
      self
    end

    # A date for SEARCH: `18-Dec-2026`.
    def date(time : Time) : self
      separate << time.day << time.to_s("-%b-%Y")
      self
    end

    # Generic arguments for `Client#command` and search criteria: strings become
    # astrings, `Bytes` literals, arrays lists, `Time` search dates, `nil` NIL.
    def arg(value : String) : self
      astring(value)
    end

    def arg(value : Int) : self
      number(value)
    end

    def arg(value : Atom) : self
      atom(value.value)
    end

    def arg(value : SequenceSet) : self
      sequence_set(value)
    end

    def arg(value : Bytes) : self
      literal(value, value.size.to_i64)
    end

    def arg(value : Time) : self
      date(value)
    end

    def arg(value : Nil) : self
      nil_value
    end

    def arg(value : Array) : self
      list { value.each { |item| arg(item) } }
    end

    # Whether the text can be sent as an atom.
    def self.atom?(text : String) : Bool
      return false if text.empty? || text.compare("NIL", case_insensitive: true) == 0
      text.each_byte.all? do |byte|
        0x20 < byte < 0x7f && !byte.unsafe_chr.in?('(', ')', '{', '%', '*', '"', '\\', ']')
      end
    end

    private def quotable?(text : String) : Bool
      return false if text.bytesize > MAX_QUOTED
      text.each_byte.none? { |byte| byte.in?(0_u8, 10_u8, 13_u8) || (byte >= 0x80 && !@utf8) } &&
        (!@utf8 || text.valid_encoding?)
    end

    private def separate : IO
      @buffer << ' ' if @separate
      @separate = true
      @buffer
    end
  end
end
