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
      fill(message, data, 0)
      message
    rescue error
      Message.new(body: data).tap(&.warn(["parser failure: #{error.message}"]))
    end

    private def fill(part : Part, data : Bytes, depth : Int32) : Nil
      problems = [] of String
      header_end, body_start = split_header(data, problems)
      part.headers = Headers.parse(header_text(data[0, header_end], problems), problems)
      body = data[body_start..]
      boundary = part.boundary if part.multipart?
      if boundary
        if depth >= MAX_DEPTH
          problems << "nesting deeper than #{MAX_DEPTH} levels, not split"
          part.body = body
        else
          split_multipart(part, body, boundary, depth, problems)
        end
      else
        part.body = body
        if part.headers["Content-Type"]?.try(&.downcase.includes?("multipart/"))
          problems << "multipart without boundary, read as text/plain"
        end
        embed(part, depth, problems) if part.content_type.in?("message/rfc822", "message/global")
      end
      part.warn(problems)
    end

    private def embed(part : Part, depth : Int32, problems : Array(String)) : Nil
      if depth >= MAX_DEPTH
        problems << "nesting deeper than #{MAX_DEPTH} levels, embedded message not parsed"
        return
      end
      message = Message.new
      fill(message, part.decoded_body, depth + 1)
      part.message = message
    end

    # Returns where the header block ends and where the body starts. The body starts
    # after the first empty line, or at the first line that is not a header field.
    private def split_header(data : Bytes, problems : Array(String)) : {Int32, Int32}
      position = 0
      if data.size >= 5 && String.new(data[0, 5]) == "From "
        position = (data.index(LF) || data.size - 1) + 1
        problems << "mbox From line skipped"
      end
      start = position
      while position < data.size
        eol = data.index(LF, position)
        stop = eol || data.size
        line = data[position, stop - position]
        line = line[0, line.size - 1] if line.size > 0 && line[-1] == CR
        return {position, Math.min(stop + 1, data.size)} if line.empty?
        unless header_line?(line, position > start)
          problems << (position == start ? "no header fields" : "missing empty line after header")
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
    private def header_text(bytes : Bytes, problems : Array(String)) : String
      text = String.new(bytes)
      return text if text.valid_encoding?
      problems << "8-bit header data that is not UTF-8, read as Windows-1252"
      text.split('\n').map { |line| line.valid_encoding? ? line : Charset.latin1(line.to_slice) }.join('\n')
    end

    private def split_multipart(part : Part, body : Bytes, boundary : String, depth : Int32, problems : Array(String)) : Nil
      delimiter = "--#{boundary}".to_slice
      chunks = [] of Bytes
      current = nil
      closed = false
      while found = next_delimiter(body, delimiter, current || 0)
        index, line_end, closed = found
        finish = Math.max(content_end(body, index), current || 0)
        if start = current
          chunks << body[start...finish]
        elsif index > 0
          part.preamble = String.new(body[0, finish])
        end
        current = line_end
        break if closed
      end
      if current.nil?
        problems << "no boundary delimiter found"
        chunks << body
      elsif closed
        part.epilogue = String.new(body[current..]) if current < body.size
      else
        chunks << body[current..]
        problems << "missing closing boundary"
      end
      part.parts = chunks.map do |chunk|
        Part.new.tap { |child| fill(child, chunk, depth + 1) }
      end
    end

    # The next delimiter line at or after `from`: its offset, the offset of the line
    # after it, and whether it is the closing delimiter.
    private def next_delimiter(body : Bytes, delimiter : Bytes, from : Int32) : {Int32, Int32, Bool}?
      while index = find(body, delimiter, from)
        after = index + delimiter.size
        close = body[after]? == '-'.ord && body[after + 1]? == '-'.ord
        eol = body.index(LF, after) || body.size
        rest = body[(close ? after + 2 : after)...eol]
        if (index == 0 || body[index - 1] == LF) && rest.all? { |byte| byte == ' '.ord || byte == '\t'.ord || byte == CR }
          return {index, Math.min(eol + 1, body.size), close}
        end
        from = index + 1
      end
    end

    # The end of a part's content: the line break before a delimiter belongs to it.
    private def content_end(body : Bytes, index : Int32) : Int32
      return index if index == 0
      index -= 1 if body[index - 1] == LF
      index -= 1 if index > 0 && body[index - 1] == CR
      index
    end

    private def find(haystack : Bytes, needle : Bytes, from : Int32) : Int32?
      while from < haystack.size && (index = haystack.index(needle[0], from))
        return if index + needle.size > haystack.size
        return index if haystack[index, needle.size] == needle
        from = index + 1
      end
      nil
    end
  end
end
