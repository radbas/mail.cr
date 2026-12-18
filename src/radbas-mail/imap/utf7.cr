require "base64"

module Radbas::Mail::IMAP
  # Modified UTF-7 for mailbox names (RFC 3501 §5.1.3).
  #
  # ```
  # IMAP::UTF7.encode("Entwürfe")   # => "Entw&APw-rfe"
  # IMAP::UTF7.decode("&ZeVnLIqe-") # => "日本語"
  # ```
  module UTF7
    extend self

    # Encodes a UTF-8 mailbox name.
    def encode(name : String) : String
      String.build do |io|
        run = [] of Char
        name.each_char do |char|
          if 0x20 <= char.ord <= 0x7e
            flush(io, run)
            char == '&' ? io << "&-" : io << char
          else
            run << char
          end
        end
        flush(io, run)
      end
    end

    # Decodes a mailbox name. Invalid sequences are kept as they are, so names that are
    # not valid modified UTF-7 (for example raw UTF-8) pass through unchanged.
    def decode(name : String) : String
      return name unless name.includes?('&')
      String.build do |io|
        reader = name
        while start = reader.index('&')
          io << reader[0, start]
          stop = reader.index('-', start + 1)
          unless stop
            io << reader[start..]
            reader = ""
            break
          end
          encoded = reader[start + 1...stop]
          if encoded.empty?
            io << '&'
          elsif text = decode_run(encoded)
            io << text
          else
            io << reader[start..stop]
          end
          reader = reader[stop + 1..]
        end
        io << reader
      end
    end

    private def flush(io : IO, run : Array(Char)) : Nil
      return if run.empty?
      units = IO::Memory.new
      run.each do |char|
        ord = char.ord
        if ord >= 0x10000
          ord -= 0x10000
          units.write_bytes((0xd800 + (ord >> 10)).to_u16, IO::ByteFormat::BigEndian)
          units.write_bytes((0xdc00 + (ord & 0x3ff)).to_u16, IO::ByteFormat::BigEndian)
        else
          units.write_bytes(ord.to_u16, IO::ByteFormat::BigEndian)
        end
      end
      io << '&' << Base64.strict_encode(units.to_slice).delete('=').tr("/", ",") << '-'
      run.clear
    end

    private def decode_run(encoded : String) : String?
      return nil unless encoded.each_char.all? { |c| c.ascii_alphanumeric? || c == '+' || c == ',' }
      padded = encoded.tr(",", "/") + "=" * ((4 - encoded.size % 4) % 4)
      bytes = Base64.decode(padded)
      return nil if bytes.size.odd?
      units = Array(UInt16).new(bytes.size // 2) { |i| (bytes[2 * i].to_u16 << 8) | bytes[2 * i + 1] }
      String.build do |io|
        i = 0
        while i < units.size
          unit = units[i]
          if 0xd800 <= unit <= 0xdbff && i + 1 < units.size && 0xdc00 <= units[i + 1] <= 0xdfff
            io << (0x10000 + ((unit.to_i32 - 0xd800) << 10) + (units[i + 1].to_i32 - 0xdc00)).chr
            i += 2
          elsif 0xd800 <= unit <= 0xdfff
            return nil
          else
            io << unit.to_i32.chr
            i += 1
          end
        end
      end
    rescue Base64::Error
      nil
    end
  end
end
