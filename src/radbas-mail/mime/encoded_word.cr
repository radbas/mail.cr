require "./encoding"

module Radbas::Mail::MIME
  # Converts text in a named charset to UTF-8, leniently.
  #
  # Charset names go through an alias table for common mislabelings (`latin1`,
  # `ks_c_5601-1987`, `gb2312`, …). ISO-8859-1 and US-ASCII are decoded as
  # Windows-1252, like browsers do. Undecodable bytes are dropped or replaced and a
  # warning is added; unknown charsets are read as UTF-8 with a Windows-1252 fallback.
  module Charset
    extend self

    # Charsets read as UTF-8 (with a Windows-1252 fallback for 8-bit data, except for
    # declared UTF-8, where invalid bytes are replaced).
    UTF8 = {"", "utf-8", "utf8", "us-ascii", "ascii", "ansi_x3.4-1968", "x-unknown",
            "unknown-8bit", "unknown", "8bit", "default"}

    # Charsets decoded as Windows-1252, a superset of the printable ISO-8859-1 range.
    LATIN1 = {"iso-8859-1", "iso8859-1", "iso_8859-1", "latin1", "latin-1", "l1",
              "cp819", "windows-1252", "cp1252", "x-cp1252"}

    # Mislabeled or legacy names mapped to the iconv name of a compatible charset.
    ALIASES = {
      "utf-7"             => "UTF-7",
      "unicode-1-1-utf-7" => "UTF-7",
      "ks_c_5601-1987"    => "CP949",
      "ks_c_5601-1989"    => "CP949",
      "ks_c_5601"         => "CP949",
      "ksc5601"           => "CP949",
      "euc-kr"            => "CP949",
      "gb2312"            => "GB18030",
      "gb_2312-80"        => "GB18030",
      "gbk"               => "GB18030",
      "x-gbk"             => "GB18030",
      "cp936"             => "GB18030",
      "big5"              => "BIG5-HKSCS",
      "x-x-big5"          => "BIG5-HKSCS",
      "shift_jis"         => "CP932",
      "shift-jis"         => "CP932",
      "sjis"              => "CP932",
      "x-sjis"            => "CP932",
      "windows-31j"       => "CP932",
      "iso-8859-8-i"      => "ISO-8859-8",
      "iso-8859-8-e"      => "ISO-8859-8",
      "iso-8859-6-i"      => "ISO-8859-6",
      "iso-8859-6-e"      => "ISO-8859-6",
      "windows-874"       => "CP874",
      "tis-620"           => "CP874",
      "iso-8859-11"       => "CP874",
      "macintosh"         => "MACINTOSH",
      "x-mac-roman"       => "MACINTOSH",
    }

    # Decodes *bytes* in *charset* to a valid UTF-8 string. Never raises.
    def decode(bytes : Bytes, charset : String?, warnings : Array(String)? = nil) : String
      name = normalize(charset)
      return utf8(bytes, name, warnings) if UTF8.includes?(name)
      return latin1(bytes) if LATIN1.includes?(name)
      name = ALIASES[name]? || name.sub(/\A(?:x-)?cp-?(\d+)\z/, "CP\\1")
      convert(bytes, name, charset, warnings)
    end

    # Decodes *bytes* as Windows-1252, falling back to ISO-8859-1 (which maps every byte).
    def latin1(bytes : Bytes) : String
      String.new(bytes, "WINDOWS-1252")
    rescue ArgumentError
      String.new(bytes, "ISO-8859-1")
    end

    private def utf8(bytes : Bytes, name : String, warnings : Array(String)?) : String
      string = String.new(bytes)
      return string if string.valid_encoding?
      if name.starts_with?("utf")
        warnings.try &.<< "invalid UTF-8 data replaced"
        string.scrub
      else
        warnings.try &.<< "8-bit data in #{name.empty? ? "unlabeled" : name} text read as Windows-1252"
        latin1(bytes)
      end
    end

    private def convert(bytes : Bytes, name : String, label : String?, warnings : Array(String)?) : String
      String.new(bytes, name)
    rescue error : ArgumentError
      if error.message.to_s.starts_with?("Invalid encoding")
        warnings.try &.<< "unknown charset #{label.inspect}"
        return utf8(bytes, "unknown", warnings)
      end
      warnings.try &.<< "invalid #{label} data skipped"
      begin
        String.new(bytes, name, invalid: :skip)
      rescue ArgumentError
        utf8(bytes, "unknown", nil)
      end
    end

    private def normalize(charset : String?) : String
      charset.to_s.strip.strip('"').downcase
    end
  end

  # RFC 2047 encoded words (`=?charset?B|Q?text?=`) in header values.
  module EncodedWord
    extend self

    # An encoded word; the charset may carry an RFC 2231 language suffix (`*en`).
    PATTERN = /=\?([^?\s]+)\?([BbQq])\?([^?]*)\?=/

    # Longest allowed encoded word (RFC 2047 §2).
    MAX_LENGTH = 75

    # Decodes all encoded words in *text*. Whitespace between adjacent encoded words is
    # dropped, and adjacent words in the same charset are joined before charset decoding,
    # so multibyte characters split across words survive. Malformed words stay as they are.
    def decode(text : String, warnings : Array(String)? = nil) : String
      return text unless text.includes?("=?")
      String.build do |io|
        pending = IO::Memory.new
        pending_charset = nil
        position = 0
        text.scan(PATTERN) do |match|
          gap = text[position...match.begin(0)]
          unless pending_charset && gap.blank?
            flush(io, pending, pending_charset, warnings)
            pending_charset = nil
            io << gap
          end
          charset = match[1].split('*').first
          if pending_charset.nil? || pending_charset.compare(charset, case_insensitive: true) != 0
            flush(io, pending, pending_charset, warnings)
            pending_charset = charset
          end
          pending.write(decode_payload(match[2], match[3], warnings))
          position = match.end(0)
        end
        flush(io, pending, pending_charset, warnings)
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
      needs = [] of Bool
      # Runs of spaces after an encoded word are encoded with it, or decoding would drop them.
      words.each { |word| needs << (word.empty? ? needs.last? || false : needs_encoding?(word, phrase)) }
      return text unless needs.present?
      output = [] of String
      i = 0
      while i < words.size
        if needs[i]
          j = i
          while j + 1 < words.size && needs[j + 1]
            j += 1
          end
          output << encode_words(words[i..j].join(' '))
          i = j + 1
        else
          output << words[i]
          i += 1
        end
      end
      output.join(' ')
    end

    private def needs_encoding?(word : String, phrase : Bool) : Bool
      word.each_char do |char|
        return true if !char.ascii? || char.ascii_control?
        return true if phrase && !atext?(char)
      end
      word.includes?("=?")
    end

    # RFC 5322 atext (plus `.`, which is common in unquoted display names).
    def atext?(char : Char) : Bool
      char.ascii_alphanumeric? || "!#$%&'*+-/=?^_`{|}~.".includes?(char)
    end

    private def encode_words(text : String) : String
      escaped = text.each_char.count { |char| q_cost(char.to_s) > 1 }
      mode = escaped * 2 > text.size ? 'B' : 'Q'
      prefix = "=?UTF-8?#{mode}?"
      room = MAX_LENGTH - prefix.size - 2
      chunks = [] of String
      chunk = String::Builder.new
      used = 0
      text.each_char do |char|
        cost = mode == 'B' ? char.bytesize : q_cost(char.to_s)
        limit = mode == 'B' ? room // 4 * 3 : room
        if used + cost > limit && used > 0
          chunks << chunk.to_s
          chunk = String::Builder.new
          used = 0
        end
        chunk << char
        used += cost
      end
      chunks << chunk.to_s
      chunks.map { |part| prefix + (mode == 'B' ? Base64.strict_encode(part) : q_encode(part)) + "?=" }.join(' ')
    end

    private def q_cost(text : String) : Int32
      text.to_slice.sum { |byte| q_safe?(byte) ? 1 : 3 }
    end

    private def q_safe?(byte : UInt8) : Bool
      byte.unsafe_chr.ascii_alphanumeric? || byte.unsafe_chr.in?('!', '*', '+', '-', '/', ' ')
    end

    private def q_encode(text : String) : String
      String.build do |io|
        text.each_byte do |byte|
          if byte == 0x20
            io << '_'
          elsif q_safe?(byte)
            io.write_byte(byte)
          else
            io << '=' << Encoding::HEX[byte >> 4] << Encoding::HEX[byte & 0x0F]
          end
        end
      end
    end

    private def decode_payload(mode : String, payload : String, warnings : Array(String)?) : Bytes
      if mode.compare("B", case_insensitive: true) == 0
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
        high = bytes[i + 1]?.try(&.unsafe_chr.to_i?(16))
        low = bytes[i + 2]?.try(&.unsafe_chr.to_i?(16))
        if byte == '='.ord && high && low
          io.write_byte((high * 16 + low).to_u8)
          i += 3
        else
          io.write_byte(byte == '_'.ord ? 0x20_u8 : byte)
          i += 1
        end
      end
      io.to_slice
    end

    private def flush(io : IO, pending : IO::Memory, charset : String?, warnings : Array(String)?) : Nil
      return unless charset
      io << Charset.decode(pending.to_slice.dup, charset, warnings)
      pending.clear
    end
  end
end
