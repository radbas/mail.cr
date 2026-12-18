require "../error"
require "../transport/connection"

module Radbas::Mail::SMTP
  # A (possibly multi-line) SMTP reply (RFC 5321 §4.2).
  struct Response
    # The three-digit reply code, for example `250`.
    getter code : Int32

    # The RFC 3463 enhanced status code of the first line, for example `"2.1.0"`, or `nil`.
    #
    # It is detected by its `class.subject.detail` prefix, whose class must match the
    # first digit of `code`, so it does not depend on ENHANCEDSTATUSCODES being advertised.
    getter enhanced_code : String?

    # The text of each reply line, without the code and separator (`"250-"` / `"250 "`).
    getter lines : Array(String)

    ENHANCED_CODE = /\A([245])\.\d{1,3}\.\d{1,3}(?= |\z)/
    LINE          = /\A([2-5]\d\d)(?:([ -])|\z)/

    def initialize(@code : Int32, @lines : Array(String))
      if (first = @lines.first?) && (match = ENHANCED_CODE.match(first)) && match[1].to_i == @code // 100
        @enhanced_code = match[0]
      end
    end

    # Reads one reply. Raises `ProtocolError` on a malformed line or when the codes of
    # a multi-line reply differ.
    def self.read(connection : Transport::Connection) : Response
      code = nil
      lines = [] of String
      loop do
        line = connection.read_line
        match = LINE.match(line) || raise ProtocolError.new("Malformed SMTP reply: #{line.inspect}")
        line_code = match[1].to_i
        if code && code != line_code
          raise ProtocolError.new("SMTP reply code changed from #{code} to #{line_code}")
        end
        code = line_code
        lines << (line.bytesize > 4 ? line.byte_slice(4) : "")
        return new(line_code, lines) unless match[2]? == "-"
      end
    end

    # The text lines joined by newlines.
    def text : String
      lines.join('\n')
    end

    # 2xx: the command succeeded.
    def success? : Bool
      code // 100 == 2
    end

    # 3xx: the server waits for more input (DATA content, AUTH response).
    def positive_intermediate? : Bool
      code // 100 == 3
    end

    # 4xx: temporary failure; the command may succeed later.
    def transient_failure? : Bool
      code // 100 == 4
    end

    # 5xx: permanent failure.
    def permanent_failure? : Bool
      code // 100 == 5
    end

    def to_s(io : IO) : Nil
      io << code
      lines.each_with_index do |line, i|
        io << (i == 0 ? ' ' : '\n') << line
      end
    end
  end

  # Raised on a 4xx/5xx reply, or on any reply code other than the expected one.
  # The session stays usable.
  class ResponseError < Error
    getter response : Response

    def initialize(@response : Response)
      super("SMTP error: #{response}")
    end

    # Shortcut for `response.code`.
    def code : Int32
      response.code
    end
  end

  # Raised by `Client#send` when recipients were refused and the transaction was aborted:
  # with `partial: false` when any recipient was refused, otherwise when all were.
  # `response` is the first refusal.
  class RecipientsError < ResponseError
    # Each refused recipient with the server's reply.
    getter rejected : Hash(String, Response)

    def initialize(@rejected : Hash(String, Response))
      super(@rejected.first_value)
      @message = "SMTP recipients refused: #{@rejected.join(", ") { |rcpt, response| "<#{rcpt}> #{response}" }}"
    end
  end

  # The outcome of `Client#send`.
  struct SendResult
    # The server's final reply to the message data.
    getter response : Response

    # Each refused recipient with the server's reply. Only `partial: true` delivers with
    # refused recipients, so it is empty otherwise.
    getter rejected : Hash(String, Response)

    def initialize(@response : Response, @rejected : Hash(String, Response) = {} of String => Response)
    end
  end
end
