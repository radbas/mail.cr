require "./encoded_word"

module Radbas::Mail::MIME
  # A mailbox: an optional display name and an email address.
  #
  # ```
  # Address.parse(%("Doe, John" <john@example.com>)).try &.name # => "Doe, John"
  # Address.new("Doe, John", "john@example.com").to_s           # => "\"Doe, John\" <john@example.com>"
  # ```
  struct Address
    # The decoded display name, or `nil` if there is none.
    getter name : String?
    # The address (`local@domain`), as given. It may lack a domain in malformed mail.
    getter email : String

    def initialize(name : String?, @email : String)
      @name = name.try &.presence
    end

    def initialize(@email : String)
      @name = nil
    end

    # Parses the first address in *text*, or returns `nil` if there is none.
    def self.parse(text : String) : Address?
      parse_list(text).first?
    end

    # Parses an RFC 5322 address list leniently. Display names may be quoted, unquoted or
    # encoded words; a comment serves as the name of a bare address; groups are
    # flattened into their members; empty entries are skipped.
    def self.parse_list(text : String) : Array(Address)
      Parser.new(text).parse
    end

    # Formats addresses for a header field, separated by `, `.
    def self.format_list(addresses : Enumerable(Address)) : String
      addresses.join(", ")
    end

    # Formats the address for a header field, quoting or encoding the name as needed.
    def to_s(io : IO) : Nil
      if name = @name
        io << Address.format_phrase(name) << " <" << email << '>'
      else
        io << email
      end
    end

    # Formats a display name as atoms, a quoted string or encoded words.
    def self.format_phrase(name : String) : String
      return name if atom_phrase?(name)
      return %("#{name.gsub(/(["\\])/, "\\\\\\1")}") if quotable_phrase?(name)
      EncodedWord.encode(name, phrase: true)
    end

    # Words of atext that do not look like encoded words: usable without quoting.
    private def self.atom_phrase?(name : String) : Bool
      return false if name.includes?("=?")
      name.each_char.all? { |char| char == ' ' || EncodedWord.atext?(char) }
    end

    # Printable ASCII: usable as a quoted string.
    private def self.quotable_phrase?(name : String) : Bool
      name.ascii_only? && name.each_char.none?(&.ascii_control?)
    end

    # Char-level address list parser; see `Address.parse_list`.
    private struct Parser
      def initialize(text : String)
        @chars = text.chars
        @index = 0
        @addresses = [] of Address
        @phrase = String::Builder.new
        @raw = String::Builder.new
        @angle = nil.as(String?)
        @comment = nil.as(String?)
      end

      def parse : Array(Address)
        while char = next_char
          case char
          when '"'
            quoted = read_until('"')
            @phrase << quoted
            @raw << '"' << quoted << '"'
          when '('
            @comment ||= read_comment
          when '<'
            @angle = read_until('>')
          when ',', ';'
            finish
          when ':'
            # A group name ("Team:"); its members follow and are flattened.
            reset if @angle.nil?
          else
            @phrase << char
            @raw << char
          end
        end
        finish
        @addresses
      end

      private def next_char : Char?
        char = @chars[@index]?
        @index += 1
        char
      end

      # Reads up to the unescaped *close* character or the end and returns the content.
      private def read_until(close : Char) : String
        String.build do |io|
          while (char = next_char) && char != close
            char = next_char || break if char == '\\' && close == '"'
            io << char
          end
        end
      end

      private def read_comment : String
        depth = 1
        String.build do |io|
          while char = next_char
            if char == '\\'
              io << (next_char || break)
              next
            end
            depth += 1 if char == '('
            depth -= 1 if char == ')'
            break if depth == 0
            io << char
          end
        end
      end

      private def finish : Nil
        if angle = @angle
          email = angle.strip
          # Drop an obsolete source route (`<@relay:john@example.com>`).
          email = email.split(':').last if email.starts_with?('@')
          name = @phrase.to_s
        else
          email = @raw.to_s.strip
          email = email.gsub(/\s+/, "") unless email.starts_with?('"')
          name = @comment
        end
        name = name.try { |value| EncodedWord.decode(value).gsub(/\s+/, ' ').strip }
        @addresses << Address.new(name, email) unless email.empty?
        reset
      end

      private def reset : Nil
        @phrase = String::Builder.new
        @raw = String::Builder.new
        @angle = nil
        @comment = nil
      end
    end
  end
end
