module Radbas::Mail::SMTP
  # Converts message data into the DATA wire format (RFC 5321 §4.5.2) while streaming.
  #
  # - Lines starting with `.` get an extra `.` (dot-stuffing).
  # - Bare LF and bare CR are normalized to CRLF, as SMTP requires CRLF line endings.
  # - `#finish` adds a final CRLF if the data does not end with one, then `.` CRLF.
  #
  # Chunks may be split anywhere, including between CR and LF. Lines are not wrapped;
  # keeping them within 998 bytes is the job of whoever builds the message.
  #
  # ```
  # encoder = DataEncoder.new(io)
  # encoder.write("a\n.b".to_slice)
  # encoder.finish # io contains "a\r\n..b\r\n.\r\n"
  # ```
  class DataEncoder
    CR  = '\r'.ord.to_u8
    LF  = '\n'.ord.to_u8
    DOT = '.'.ord.to_u8

    @line_start = true
    @pending_cr = false

    def initialize(@output : IO)
    end

    # Encodes a chunk of message data.
    def write(chunk : Bytes) : Nil
      chunk.each do |byte|
        if @pending_cr
          @pending_cr = false
          newline
          next if byte == LF
        end

        case byte
        when CR then @pending_cr = true
        when LF then newline
        else
          @output.write_byte(DOT) if @line_start && byte == DOT
          @output.write_byte(byte)
          @line_start = false
        end
      end
    end

    # Terminates the data with `.` CRLF, adding a CRLF before it if needed.
    def finish : Nil
      newline if @pending_cr || !@line_start
      @pending_cr = false
      @output << ".\r\n"
    end

    private def newline : Nil
      @output << "\r\n"
      @line_start = true
    end
  end
end
