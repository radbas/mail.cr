require "base64"

module Radbas::Mail::MIME
  # Content-Transfer-Encoding helpers: Base64 and Quoted-Printable (RFC 2045 §6).
  #
  # Encoders produce standards-compliant output with CRLF line breaks. Decoders are
  # lenient: they never raise and report problems to the optional *warnings* array.
  module Encoding
    extend self

    # Maximum encoded line length (without CRLF) for Base64 and Quoted-Printable.
    LINE_LENGTH = 76

    HEX = "0123456789ABCDEF"

    # Longest line, in bytes without CRLF, that may be sent as `7bit` (RFC 5322 §2.1.1).
    MAX_LINE_LENGTH = 998

    # Encodes *data* as Base64 with 76-character lines separated by CRLF.
    # The result ends with CRLF unless it is empty.
    def base64_encode(data : Bytes | String) : String
      encoded = Base64.strict_encode(data)
      String.build do |io|
        0.step(to: encoded.size - 1, by: LINE_LENGTH) do |i|
          io << encoded[i, LINE_LENGTH] << "\r\n"
        end
      end
    end

    # Decodes Base64 leniently: characters outside the alphabet (line breaks, spaces,
    # garbage) are skipped and padding is optional. The URL-safe alphabet is accepted too.
    def base64_decode(data : Bytes | String, warnings : Array(String)? = nil) : Bytes
      data = data.to_slice
      io = IO::Memory.new(data.size * 3 // 4)
      buffer = 0
      bits = 0
      garbage = false
      data.each do |byte|
        value = base64_value(byte)
        if value.nil?
          # Padding ends a group; drop its leftover bits so concatenated blobs decode.
          bits = 0 if byte == '='.ord
          garbage = true unless byte.unsafe_chr.ascii_whitespace? || byte == '='.ord
          next
        end
        buffer = ((buffer << 6) | value) & 0xFFFFFF
        bits += 6
        if bits >= 8
          bits -= 8
          io.write_byte(((buffer >> bits) & 0xFF).to_u8)
        end
      end
      warnings.try &.<< "invalid characters in base64 data" if garbage
      warnings.try &.<< "truncated base64 data" if bits >= 6
      io.to_slice
    end

    # Encodes *data* as Quoted-Printable with lines of at most 76 characters.
    #
    # With `text: true` the input is treated as text: CRLF and bare LF become hard line
    # breaks (CRLF). With `text: false` every byte is preserved, CR and LF included.
    def qp_encode(data : Bytes | String, text : Bool = true) : String
      bytes = data.to_slice
      String.build do |io|
        start = 0
        while text && (eol = bytes.index('\n'.ord.to_u8, start))
          line = bytes[start, eol - start]
          line = line[0, line.size - 1] if line.size > 0 && line[-1] == '\r'.ord
          qp_encode_line(io, line)
          io << "\r\n"
          start = eol + 1
        end
        qp_encode_line(io, bytes[start..])
      end
    end

    # Decodes Quoted-Printable leniently: invalid `=` escapes are kept literally, soft line
    # breaks are removed (also with trailing whitespace after `=`), and trailing whitespace
    # added by transports is stripped. Line endings are preserved as they are.
    def qp_decode(data : Bytes | String, warnings : Array(String)? = nil) : Bytes
      data = data.to_slice
      io = IO::Memory.new(data.size)
      bad = false
      pos = 0
      while pos < data.size
        eol = data.index('\n'.ord.to_u8, pos)
        stop = eol || data.size
        line = data[pos, stop - pos]
        cr = line.size > 0 && line[-1] == '\r'.ord
        line = line[0, line.size - 1] if cr
        line = rstrip_blank(line)
        soft = line.size > 0 && line[-1] == '='.ord
        line = line[0, line.size - 1] if soft
        bad = true if qp_decode_line(io, line)
        if eol && !soft
          io.write_byte('\r'.ord.to_u8) if cr
          io.write_byte('\n'.ord.to_u8)
        end
        pos = stop + 1
      end
      warnings.try &.<< "invalid quoted-printable escape" if bad
      io.to_slice
    end

    # Returns the transfer encoding the builder uses for *data*: `7bit` for short-lined
    # ASCII without bare CR/LF, `quoted-printable` for text with less than a third
    # non-ASCII bytes and `base64` otherwise. Text must use CRLF line endings already.
    def choose(data : Bytes, text : Bool) : String
      return "7bit" if seven_bit?(data)
      return "base64" unless text
      escaped = data.count { |byte| byte >= 0x80 || (byte < 0x20 && !byte.in?(0x09, 0x0A, 0x0D)) }
      escaped * 3 < data.size ? "quoted-printable" : "base64"
    end

    # True if *data* is ASCII without NUL, uses only CRLF line breaks and has no line
    # longer than `MAX_LINE_LENGTH` bytes, so it can be sent as `7bit`.
    def seven_bit?(data : Bytes) : Bool
      line = 0
      data.each_with_index do |byte, i|
        return false if byte >= 0x80 || byte == 0
        case byte
        when 0x0D
          return false unless data[i + 1]? == 0x0A
        when 0x0A
          return false unless i > 0 && data[i - 1] == 0x0D
          line = -1
        end
        line += 1
        return false if line > MAX_LINE_LENGTH
      end
      true
    end

    # :nodoc:
    # Writes *byte* as two uppercase hex digits.
    def write_hex(io : IO, byte : UInt8) : Nil
      io << HEX[byte >> 4] << HEX[byte & 0x0F]
    end

    # :nodoc:
    # The byte encoded by the two hex digits at *index* of *bytes*, or `nil` if there
    # are no two hex digits.
    def hex_byte(bytes : Bytes, index : Int) : UInt8?
      high = bytes[index]?.try(&.unsafe_chr.to_i?(16))
      low = bytes[index + 1]?.try(&.unsafe_chr.to_i?(16))
      (high * 16 + low).to_u8 if high && low
    end

    private def qp_encode_line(io : IO, bytes : Bytes) : Nil
      column = 0
      bytes.each_with_index do |byte, i|
        last = i == bytes.size - 1
        literal = (33 <= byte <= 126 && byte != '='.ord) || (byte.in?(0x20, 0x09) && !last)
        width = literal ? 1 : 3
        # Keep room for the soft break `=`, unless this is the last char of the line.
        limit = last ? LINE_LENGTH : LINE_LENGTH - 1
        if column + width > limit
          io << "=\r\n"
          column = 0
        end
        if literal
          io.write_byte(byte)
        else
          io << '='
          write_hex(io, byte)
        end
        column += width
      end
    end

    # Writes the decoded line and returns true if an invalid escape was found.
    private def qp_decode_line(io : IO, line : Bytes) : Bool
      bad = false
      i = 0
      while i < line.size
        byte = line[i]
        if byte == '='.ord
          if decoded = hex_byte(line, i + 1)
            io.write_byte(decoded)
            i += 3
            next
          end
          bad = true
        end
        io.write_byte(byte)
        i += 1
      end
      bad
    end

    private def rstrip_blank(line : Bytes) : Bytes
      size = line.size
      while size > 0 && line[size - 1].in?(0x20, 0x09)
        size -= 1
      end
      line[0, size]
    end

    private def base64_value(byte : UInt8) : Int32?
      case byte
      when 'A'.ord..'Z'.ord then byte - 'A'.ord
      when 'a'.ord..'z'.ord then byte - 'a'.ord + 26
      when '0'.ord..'9'.ord then byte - '0'.ord + 52
      when '+'.ord, '-'.ord then 62
      when '/'.ord, '_'.ord then 63
      end.try(&.to_i32)
    end
  end
end
