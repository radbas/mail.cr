require "./message"

module Radbas::Mail::MIME
  class Message < Part
    # Parses a complete message held in memory. Never raises: malformed input is read
    # as well as possible and the problems are recorded in `#warnings` of the affected
    # parts. Accepts bare LF, 8-bit headers, missing or unterminated boundaries and
    # parses `message/rfc822` parts recursively (see `Part#message`).
    def self.parse(data : Bytes | String) : Message
      Parser.parse(data.to_slice)
    end
  end

  # The lenient in-memory MIME parser behind `Message.parse`.
  module Parser
    extend self

    # Nesting depth (multiparts and embedded messages) beyond which parts are left unsplit.
    MAX_DEPTH = 50

    CR = '\r'.ord.to_u8
    LF = '\n'.ord.to_u8

    def parse(data : Bytes) : Message
      message = Message.new
      message.warn(["empty message"]) if data.empty?
      PartReader.new(message, depth: 0).read(data)
      message
    rescue error
      Message.new(body: data).tap(&.warn(["parser failure: #{error.message}"]))
    end

    # Fills one part from its raw bytes and records the problems found on the part.
    private class PartReader
      @problems = [] of String

      def initialize(@part : Part, @depth : Int32)
      end

      def read(data : Bytes) : Nil
        header_end, body_start = split_header(data)
        @part.headers = Headers.parse(header_text(data[0, header_end]), @problems)
        body = data[body_start..]
        boundary = @part.boundary if @part.multipart?
        if boundary.nil?
          read_leaf(body)
        elsif @depth >= MAX_DEPTH
          @problems << "nesting deeper than #{MAX_DEPTH} levels, not split"
          @part.body = body
        else
          read_multipart(body, boundary)
        end
        @part.warn(@problems)
      end

      # Returns where the header block ends and where the body starts. The body starts
      # after the first empty line, or at the first line that is not a header field.
      private def split_header(data : Bytes) : {Int32, Int32}
        position = 0
        if data.size >= 5 && String.new(data[0, 5]) == "From "
          position = (data.index(LF) || data.size - 1) + 1
          @problems << "mbox From line skipped"
        end
        start = position
        while position < data.size
          eol = data.index(LF, position)
          stop = eol || data.size
          line = data[position, stop - position]
          line = line[0, line.size - 1] if line.size > 0 && line[-1] == CR
          return {position, Math.min(stop + 1, data.size)} if line.empty?
          unless header_line?(line, continuation_allowed: position > start)
            @problems << (position == start ? "no header fields" : "missing empty line after header")
            return {position, position}
          end
          position = stop + 1
        end
        {data.size, data.size}
      end

      private def header_line?(line : Bytes, continuation_allowed : Bool) : Bool
        return continuation_allowed if line[0] == ' '.ord || line[0] == '\t'.ord
        colon = line.index(':'.ord.to_u8)
        return false unless colon && colon > 0
        name = String.new(line[0, colon]).rstrip(" \t")
        !name.empty? && name.each_byte.all? { |byte| 33 <= byte <= 126 }
      end

      # Header bytes as a String: UTF-8 when valid, otherwise Windows-1252 per line.
      private def header_text(bytes : Bytes) : String
        text = String.new(bytes)
        return text if text.valid_encoding?
        @problems << "8-bit header data that is not UTF-8, read as Windows-1252"
        text.split('\n').join('\n') { |line| line.valid_encoding? ? line : Charset.latin1(line.to_slice) }
      end

      private def read_leaf(body : Bytes) : Nil
        @part.body = body
        if @part.headers["Content-Type"]?.try(&.downcase.includes?("multipart/"))
          @problems << "multipart without boundary, read as text/plain"
        end
        embed if @part.content_type.in?("message/rfc822", "message/global")
      end

      private def embed : Nil
        if @depth >= MAX_DEPTH
          @problems << "nesting deeper than #{MAX_DEPTH} levels, embedded message not parsed"
          return
        end
        message = Message.new
        PartReader.new(message, @depth + 1).read(@part.decoded_body)
        @part.message = message
      end

      private def read_multipart(body : Bytes, boundary : String) : Nil
        scanner = DelimiterScanner.new(body, boundary)
        chunks = [] of Bytes
        current = nil
        closed = false
        while found = scanner.next_delimiter(current || 0)
          index, line_end, closed = found
          finish = Math.max(content_end(body, index), current || 0)
          if start = current
            chunks << body[start...finish]
          elsif index > 0
            @part.preamble = String.new(body[0, finish])
          end
          current = line_end
          break if closed
        end
        if current.nil?
          @problems << "no boundary delimiter found"
          chunks << body
        elsif closed
          @part.epilogue = String.new(body[current..]) if current < body.size
        else
          chunks << body[current..]
          @problems << "missing closing boundary"
        end
        @part.parts = chunks.map { |chunk| read_child(chunk) }
      end

      private def read_child(data : Bytes) : Part
        child = Part.new
        PartReader.new(child, @depth + 1).read(data)
        child
      end

      # The end of a part's content: the line break before a delimiter belongs to it.
      private def content_end(body : Bytes, index : Int32) : Int32
        return index if index == 0
        index -= 1 if body[index - 1] == LF
        index -= 1 if index > 0 && body[index - 1] == CR
        index
      end
    end

    # Finds the delimiter lines (`--boundary`, `--boundary--`) in a multipart body.
    private struct DelimiterScanner
      @delimiter : Bytes

      def initialize(@body : Bytes, boundary : String)
        @delimiter = "--#{boundary}".to_slice
      end

      # The next delimiter line at or after *from*: its offset, the offset of the line
      # after it, and whether it is the closing delimiter.
      def next_delimiter(from : Int32) : {Int32, Int32, Bool}?
        while index = find(from)
          after = index + @delimiter.size
          closing = @body[after]? == '-'.ord && @body[after + 1]? == '-'.ord
          eol = @body.index(LF, after) || @body.size
          rest = @body[(closing ? after + 2 : after)...eol]
          if line_start?(index) && rest.all?(&.in?(' '.ord, '\t'.ord, CR))
            return {index, Math.min(eol + 1, @body.size), closing}
          end
          from = index + 1
        end
      end

      private def line_start?(index : Int32) : Bool
        index == 0 || @body[index - 1] == LF
      end

      private def find(from : Int32) : Int32?
        while from < @body.size && (index = @body.index(@delimiter[0], from))
          return if index + @delimiter.size > @body.size
          return index if @body[index, @delimiter.size] == @delimiter
          from = index + 1
        end
      end
    end
  end
end
