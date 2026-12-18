require "base64"
require "./charset"
require "./encoding"

module Radbas::Mail::MIME
  # RFC 2047 encoded words (`=?charset?B|Q?text?=`) in header values.
  module EncodedWord
    extend self

    # An encoded word; the charset may carry an RFC 2231 language suffix (`*en`).
    PATTERN = /=\?([^?\s]+)\?([BbQq])\?([^?]*)\?=/

    # Longest allowed encoded word (RFC 2047 §2).
    MAX_LENGTH = 75

    # Characters that may stay unescaped in Q encoding (space becomes `_`).
    private Q_SAFE = {'!', '*', '+', '-', '/', ' '}

    # Decodes all encoded words in *text*. Whitespace between adjacent encoded words is
    # dropped, and adjacent words in the same charset are joined before charset decoding,
    # so multibyte characters split across words survive. Malformed words stay as they are.
    def decode(text : String, warnings : Array(String)? = nil) : String
      return text unless text.includes?("=?")
      String.build do |io|
        run = Run.new(io, warnings)
        position = 0
        text.scan(PATTERN) do |match|
          gap = text[position...match.begin(0)]
          unless run.open? && gap.blank?
            run.flush
            io << gap
          end
          run.add(match[1].split('*').first, decode_payload(match, warnings))
          position = match.end(0)
        end
        run.flush
        io << text[position..]
      end
    end

    # Encodes *text* for a header if it needs it (non-ASCII, control characters or
    # something that looks like an encoded word); otherwise returns it unchanged.
    #
    # Only the runs of words that need encoding are encoded, as UTF-8 encoded words of at
    # most 75 characters: Q when at most half of the characters need escaping, else B.
    # With `phrase: true` (display names) words with RFC 5322 specials are encoded too.
    def encode(text : String, phrase : Bool = false) : String
      words = text.split(' ')
      needs = encoding_needs(words, phrase)
      return text unless needs.includes?(true)
      runs = words.zip(needs).chunk_while { |left, right| left[1] == right[1] }
      runs.join(' ') do |run|
        joined = run.join(' ', &.[0])
        run.first[1] ? encode_words(joined) : joined
      end
    end

    # RFC 5322 atext (plus `.`, which is common in unquoted display names).
    def atext?(char : Char) : Bool
      char.ascii_alphanumeric? || "!#$%&'*+-/=?^_`{|}~.".includes?(char)
    end

    # Encoded-word bytes of adjacent words in the same charset, decoded together.
    private class Run
      @bytes = IO::Memory.new
      @charset : String?

      def initialize(@io : IO, @warnings : Array(String)?)
      end

      def open? : Bool
        !@charset.nil?
      end

      def add(charset : String, bytes : Bytes) : Nil
        current = @charset
        flush unless current && current.compare(charset, case_insensitive: true) == 0
        @charset = charset
        @bytes.write(bytes)
      end

      def flush : Nil
        return unless charset = @charset
        @io << Charset.decode(
          @bytes.to_slice.dup,
          charset,
          @warnings,
        )
        @bytes.clear
        @charset = nil
      end
    end

    # Whether each word needs encoding. Empty words (runs of spaces) after an encoded
    # word are encoded with it, or decoding would drop them.
    private def encoding_needs(words : Array(String), phrase : Bool) : Array(Bool)
      needs = [] of Bool
      words.each do |word|
        needs << (word.empty? ? needs.last? || false : needs_encoding?(word, phrase))
      end
      needs
    end

    private def needs_encoding?(word : String, phrase : Bool) : Bool
      word.each_char do |char|
        return true if !char.ascii? || char.ascii_control?
        return true if phrase && !atext?(char)
      end
      word.includes?("=?")
    end

    # Encodes *text* as one or more encoded words separated by spaces.
    private def encode_words(text : String) : String
      escaped = text.each_char.count { |char| q_cost(char) > 1 }
      mode = escaped * 2 > text.size ? 'B' : 'Q'
      split_for_words(text, mode).join(' ') { |chunk| encoded_word(chunk, mode) }
    end

    # Splits *text* into chunks that each fit into one encoded word.
    private def split_for_words(text : String, mode : Char) : Array(String)
      room = MAX_LENGTH - "=?UTF-8?#{mode}??=".size
      limit = mode == 'B' ? room // 4 * 3 : room
      chunks = [] of String
      chunk = String::Builder.new
      used = 0
      text.each_char do |char|
        cost = mode == 'B' ? char.bytesize : q_cost(char)
        if used + cost > limit && used > 0
          chunks << chunk.to_s
          chunk = String::Builder.new
          used = 0
        end
        chunk << char
        used += cost
      end
      chunks << chunk.to_s
    end

    private def encoded_word(text : String, mode : Char) : String
      payload = mode == 'B' ? Base64.strict_encode(text) : q_encode(text)
      "=?UTF-8?#{mode}?#{payload}?="
    end

    # Encoded length of *char* in Q encoding.
    private def q_cost(char : Char) : Int32
      char.to_s.to_slice.sum { |byte| q_safe?(byte) ? 1 : 3 }
    end

    private def q_safe?(byte : UInt8) : Bool
      char = byte.unsafe_chr
      char.ascii_alphanumeric? || Q_SAFE.includes?(char)
    end

    private def q_encode(text : String) : String
      String.build do |io|
        text.each_byte do |byte|
          if byte == 0x20
            io << '_'
          elsif q_safe?(byte)
            io.write_byte(byte)
          else
            io << '='
            Encoding.write_hex(io, byte)
          end
        end
      end
    end

    # The bytes of the payload of an encoded word matched by `PATTERN`.
    private def decode_payload(match : Regex::MatchData, warnings : Array(String)?) : Bytes
      payload = match[3]
      if match[2].compare("B", case_insensitive: true) == 0
        Encoding.base64_decode(payload, warnings)
      else
        q_decode(payload)
      end
    end

    private def q_decode(payload : String) : Bytes
      io = IO::Memory.new
      bytes = payload.to_slice
      i = 0
      while i < bytes.size
        byte = bytes[i]
        if byte == '='.ord && (decoded = Encoding.hex_byte(bytes, i + 1))
          io.write_byte(decoded)
          i += 3
        else
          io.write_byte(byte == '_'.ord ? 0x20_u8 : byte)
          i += 1
        end
      end
      io.to_slice
    end
  end
end
