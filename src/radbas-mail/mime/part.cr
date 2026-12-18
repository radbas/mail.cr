require "./charset"
require "./encoding"
require "./encoded_word"
require "./headers"
require "./flowed"

module Radbas::Mail::MIME
  # A MIME entity: headers plus either a body (leaf) or child parts (multipart).
  #
  # The body is kept as on the wire, still transfer-encoded; `#decoded_body` and `#text`
  # decode it on demand. Accessors are lenient and never raise; decoding problems are
  # collected in `#warnings`.
  class Part
    property headers : Headers
    # Child parts of a multipart entity.
    property parts : Array(Part)
    # Text before the first boundary of a multipart entity (usually ignored).
    property preamble : String?
    # Text after the closing boundary of a multipart entity (usually ignored).
    property epilogue : String?
    # The embedded message of a `message/rfc822` part, if it was parsed.
    property message : Message?
    # Problems found while parsing or decoding this part.
    getter warnings = [] of String

    # The body as on the wire (still transfer-encoded). Empty for multiparts.
    getter body : Bytes

    @decoded : Bytes?

    def initialize(
      @headers : Headers = Headers.new,
      @body : Bytes = Bytes.empty,
      @parts : Array(Part) = [] of Part,
    )
    end

    def body=(body : Bytes) : Bytes
      @decoded = nil
      @body = body
    end

    # The lowercased media type, `text/plain` by default. A multipart type without a
    # boundary parameter cannot be split and is reported as `text/plain`.
    def content_type : String
      type = content_type_value
      return "text/plain" unless type.matches?(/\A[^\/\s]+\/[^\/\s]+\z/)
      return "text/plain" if type.starts_with?("multipart/") && boundary.nil?
      type
    end

    # The top-level media type, for example `text`.
    def media_type : String
      content_type.partition('/')[0]
    end

    # The media subtype, for example `plain`.
    def sub_type : String
      content_type.partition('/')[2]
    end

    # The parameters of the Content-Type header (names lowercased, values decoded).
    def content_type_params : Hash(String, String)
      header_parameters("Content-Type")[1]
    end

    # The declared charset; `us-ascii` for text parts without one, `nil` otherwise.
    def charset : String?
      content_type_params["charset"]?.try(&.presence) || (media_type == "text" ? "us-ascii" : nil)
    end

    # The multipart boundary, or `nil`.
    def boundary : String?
      return unless content_type_value.starts_with?("multipart/")
      content_type_params["boundary"]?.try(&.presence)
    end

    # The lowercased Content-Disposition (`inline`, `attachment`), or `nil`.
    def disposition : String?
      header_parameters("Content-Disposition")[0].downcase.presence
    end

    # The file name from Content-Disposition `filename` or Content-Type `name`, decoded.
    def filename : String?
      disposition_params = header_parameters("Content-Disposition")[1]
      (disposition_params["filename"]? || content_type_params["name"]?).try(&.strip.presence)
    end

    # The Content-ID without angle brackets, or `nil`.
    def content_id : String?
      headers["Content-ID"]?.try(&.strip.lchop('<').rchop('>').strip.presence)
    end

    # The lowercased Content-Transfer-Encoding, `7bit` by default.
    def transfer_encoding : String
      headers["Content-Transfer-Encoding"]?.try(&.strip.downcase.presence) || "7bit"
    end

    def multipart? : Bool
      content_type.starts_with?("multipart/")
    end

    # True for parts a mail client lists as attachments: explicit `attachment`
    # disposition, or a leaf with a file name or a non-text type that is not
    # referenced inline by Content-ID.
    def attachment? : Bool
      return false if multipart?
      return true if disposition == "attachment"
      return false if content_id
      !filename.nil? || (media_type != "text" && disposition != "inline")
    end

    # This part and all descendant parts, depth-first. Embedded messages (`#message`)
    # are not entered.
    def all_parts : Array(Part)
      list = [self.as(Part)]
      parts.each { |part| list.concat(part.all_parts) }
      list
    end

    # Yields each of `#all_parts`.
    def each_part(& : Part ->) : Nil
      all_parts.each { |part| yield part }
    end

    # The body with the transfer encoding removed. Computed once, on first use.
    def decoded_body : Bytes
      @decoded ||= begin
        warnings = [] of String
        bytes = case transfer_encoding
                when "base64"                     then Encoding.base64_decode(@body, warnings)
                when "quoted-printable"           then Encoding.qp_decode(@body, warnings)
                when "7bit", "8bit", "binary", "" then @body
                else
                  warnings << "unknown transfer encoding #{transfer_encoding}"
                  @body
                end
        warn(warnings)
        bytes
      end
    end

    # The decoded body as UTF-8 text with LF line endings, converted from `#charset`.
    # `format=flowed` text is unwrapped unless *flowed* is false (see `Flowed`).
    def text(flowed : Bool = true) : String
      warnings = [] of String
      text = Charset.decode(
        decoded_body,
        charset,
        warnings,
      )
      warn(warnings)
      text = text.lchop('\u{FEFF}').gsub("\r\n", '\n')
      return text unless flowed && content_type == "text/plain"
      params = content_type_params
      return text unless params["format"]?.try(&.downcase) == "flowed"
      Flowed.decode(text, delsp: params["delsp"]?.try(&.downcase) == "yes")
    end

    # Serializes the part with CRLF line endings. Multiparts need a `boundary` parameter
    # in their Content-Type (the `Builder` and the parser guarantee one).
    def to_s(io : IO) : Nil
      write(io)
    end

    protected def write(io : IO, except : Enumerable(String) = [] of String) : Nil
      headers.write(io, except)
      io << "\r\n"
      if parts.empty?
        write_crlf(io, @body)
      else
        write_parts(io)
      end
    end

    private def write_parts(io : IO) : Nil
      delimiter = "--#{boundary}"
      if preamble = @preamble
        write_crlf(io, preamble.to_slice)
        io << "\r\n"
      end
      parts.each do |part|
        io << delimiter << "\r\n"
        part.write(io)
        io << "\r\n"
      end
      io << delimiter << "--\r\n"
      @epilogue.try { |epilogue| write_crlf(io, epilogue.to_slice) }
    end

    # Writes *bytes* with bare LF turned into CRLF (except for binary bodies).
    private def write_crlf(io : IO, bytes : Bytes) : Nil
      return io.write(bytes) if transfer_encoding == "binary"
      start = 0
      bytes.each_with_index do |byte, i|
        next unless byte == '\n'.ord && (i == 0 || bytes[i - 1] != '\r'.ord)
        io.write(bytes[start, i - start])
        io << '\r'
        start = i
      end
      io.write(bytes[start..])
    end

    # :nodoc:
    # Adds warnings that are not recorded yet (used by the parser and the accessors).
    def warn(messages : Array(String)) : Nil
      messages.each { |message| @warnings << message unless @warnings.includes?(message) }
    end

    private def content_type_value : String
      header_parameters("Content-Type")[0].downcase
    end

    # The main value and parameters of a structured header; empty if it is missing.
    private def header_parameters(name : String) : {String, Hash(String, String)}
      Headers.parse_parameters(headers[name]? || "")
    end
  end
end
