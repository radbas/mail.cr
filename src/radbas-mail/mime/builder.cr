require "random/secure"
require "./message"

module Radbas::Mail::MIME
  # Builds standards-compliant messages.
  #
  # ```
  # message = MIME::Builder.build do |b|
  #   b.from "John Doe <john@example.com>"
  #   b.to "jane@example.com"
  #   b.subject "Grüße"
  #   b.text "Hello"
  #   b.html "<p>Hello <img src=\"cid:logo@example.com\"></p>"
  #   b.inline(
  #     "logo.png",
  #     png_bytes,
  #     content_id: "logo@example.com"
  #   )
  #   b.attach "report.pdf", pdf_bytes
  # end
  # ```
  #
  # Structure: text or HTML alone is a single part; both become `multipart/alternative`;
  # inline parts wrap the HTML (or the alternative) in `multipart/related`; attachments
  # wrap everything in `multipart/mixed`. Text is sent as UTF-8 with CRLF line breaks;
  # each part gets `7bit`, `quoted-printable` or `base64`, whichever fits. Date,
  # Message-ID and MIME-Version are added; non-ASCII headers become encoded words.
  class Builder
    # Content types guessed from file name extensions; anything else is
    # `application/octet-stream`.
    CONTENT_TYPES = {
      "txt"  => "text/plain",
      "html" => "text/html",
      "htm"  => "text/html",
      "csv"  => "text/csv",
      "ics"  => "text/calendar",
      "pdf"  => "application/pdf",
      "zip"  => "application/zip",
      "json" => "application/json",
      "xml"  => "application/xml",
      "png"  => "image/png",
      "jpg"  => "image/jpeg",
      "jpeg" => "image/jpeg",
      "gif"  => "image/gif",
      "webp" => "image/webp",
      "svg"  => "image/svg+xml",
      "eml"  => "message/rfc822",
    }

    DEFAULT_CONTENT_TYPE = "application/octet-stream"

    @from = [] of Address
    @sender : Address?
    @to = [] of Address
    @cc = [] of Address
    @bcc = [] of Address
    @reply_to = [] of Address
    @subject : String?
    @date : Time?
    @message_id : String?
    @in_reply_to : String?
    @references = [] of String
    @extra = [] of {String, String}
    @text : String?
    @html : String?
    @inlines = [] of Part
    @attachments = [] of Part

    # Yields a new builder and returns the built message.
    def self.build(& : Builder ->) : Message
      builder = new
      yield builder
      builder.build
    end

    # Adds From addresses. Strings are parsed as address lists.
    def from(*addresses : String | Address | Array(Address)) : self
      @from.concat(to_addresses(addresses))
      self
    end

    # Sets the Sender (needed when it differs from a single From).
    def sender(address : String | Address) : self
      @sender = to_addresses({address}).first?
      self
    end

    # Adds To recipients.
    def to(*addresses : String | Address | Array(Address)) : self
      @to.concat(to_addresses(addresses))
      self
    end

    # Adds Cc recipients.
    def cc(*addresses : String | Address | Array(Address)) : self
      @cc.concat(to_addresses(addresses))
      self
    end

    # Adds Bcc recipients. They are part of `Message#envelope_recipients` but never
    # serialized.
    def bcc(*addresses : String | Address | Array(Address)) : self
      @bcc.concat(to_addresses(addresses))
      self
    end

    # Adds Reply-To addresses.
    def reply_to(*addresses : String | Address | Array(Address)) : self
      @reply_to.concat(to_addresses(addresses))
      self
    end

    def subject(text : String) : self
      @subject = text
      self
    end

    # Sets the Date; the current time is used otherwise.
    def date(time : Time) : self
      @date = time
      self
    end

    # Sets the Message-ID (without angle brackets); a random one is generated otherwise.
    def message_id(id : String) : self
      @message_id = strip_id(id)
      self
    end

    # Sets In-Reply-To (a message ID without angle brackets).
    def in_reply_to(id : String) : self
      @in_reply_to = strip_id(id)
      self
    end

    # Sets References (message IDs without angle brackets, oldest first).
    def references(ids : Array(String)) : self
      @references = ids.map { |id| strip_id(id) }
      self
    end

    # Adds a custom header field. Non-ASCII values are sent as encoded words.
    def header(name : String, value : String) : self
      @extra << {name, EncodedWord.encode(value)}
      self
    end

    # Sets the plain text body.
    def text(body : String) : self
      @text = body
      self
    end

    # Sets the HTML body.
    def html(body : String) : self
      @html = body
      self
    end

    # Adds an attachment. The content type is guessed from *filename* if not given.
    def attach(
      filename : String,
      data : Bytes | IO | String,
      content_type : String? = nil,
    ) : self
      @attachments << file_part(
        filename,
        data,
        content_type,
        disposition: "attachment",
        content_id: nil,
      )
      self
    end

    # Adds an inline part (an image referenced from the HTML as `cid:content_id`).
    def inline(
      filename : String,
      data : Bytes | IO | String,
      content_id : String,
      content_type : String? = nil,
    ) : self
      @inlines << file_part(
        filename,
        data,
        content_type,
        disposition: "inline",
        content_id: strip_id(content_id),
      )
      self
    end

    # Builds the message.
    def build : Message
      root = body_part
      message = Message.new(parts: root.parts)
      message.body = root.body
      headers = message.headers
      headers.add("Date", Time::Format::RFC_2822.format(@date || Time.local))
      add_addresses(
        headers,
        "From",
        @from,
      )
      @sender.try { |sender| headers.add("Sender", sender.to_s) }
      add_addresses(
        headers,
        "To",
        @to,
      )
      add_addresses(
        headers,
        "Cc",
        @cc,
      )
      add_addresses(
        headers,
        "Bcc",
        @bcc,
      )
      add_addresses(
        headers,
        "Reply-To",
        @reply_to,
      )
      @subject.try { |subject| headers.add("Subject", EncodedWord.encode(subject)) }
      headers.add("Message-ID", "<#{@message_id || generate_id}>")
      @in_reply_to.try { |id| headers.add("In-Reply-To", "<#{id}>") }
      headers.add("References", @references.join(' ') { |id| "<#{id}>" }) unless @references.empty?
      @extra.each { |name, value| headers.add(name, value) }
      headers.add("MIME-Version", "1.0")
      root.headers.each { |name, value| headers.add(name, value) }
      message
    end

    private def body_part : Part
      text = @text.try { |body| text_part(body, "plain") }
      html = @html.try { |body| text_part(body, "html") }
      content = text && html ? multipart("alternative", [text, html]) : text || html
      attachments = @attachments.dup
      if content && html && !@inlines.empty?
        content = multipart(
          "related",
          [content] + @inlines,
          {"type" => content.content_type},
        )
      else
        attachments = @inlines + attachments
      end
      unless attachments.empty?
        content = multipart("mixed", (content ? [content] : [] of Part) + attachments)
      end
      content || text_part("", "plain")
    end

    private def text_part(body : String, subtype : String) : Part
      data = body.gsub(/\r\n|\r|\n/, "\r\n").to_slice
      encoding = Encoding.choose(data, text: true)
      part = Part.new(body: encode(data, encoding))
      part.headers.add("Content-Type", "text/#{subtype}; charset=utf-8")
      part.headers.add("Content-Transfer-Encoding", encoding)
      part
    end

    private def file_part(
      filename : String,
      data : Bytes | IO | String,
      content_type : String?,
      disposition : String,
      content_id : String?,
    ) : Part
      bytes = data.is_a?(IO) ? data.getb_to_end : data.to_slice
      type = content_type || guess_content_type(filename)
      encoding = file_encoding(type, bytes)
      part = Part.new(body: encode(bytes, encoding))
      part.headers.add("Content-Type", Headers.format_parameters(type, {"name" => filename}))
      part.headers.add("Content-Disposition", Headers.format_parameters(disposition, {"filename" => filename}))
      content_id.try { |id| part.headers.add("Content-ID", "<#{id}>") }
      part.headers.add("Content-Transfer-Encoding", encoding)
      part.message = Message.parse(bytes) if part.content_type.in?("message/rfc822", "message/global")
      part
    end

    private def guess_content_type(filename : String) : String
      CONTENT_TYPES[File.extname(filename).lchop('.').downcase]? || DEFAULT_CONTENT_TYPE
    end

    # The transfer encoding of a file part.
    private def file_encoding(type : String, bytes : Bytes) : String
      return Encoding.choose(bytes, text: false) unless type.downcase.starts_with?("message/")
      # RFC 2046 §5.2.1: no base64 or quoted-printable for messages.
      Encoding.seven_bit?(bytes) ? "7bit" : "8bit"
    end

    private def multipart(
      subtype : String,
      children : Array(Part),
      params = {} of String => String,
    ) : Part
      params = {"boundary" => unique_boundary(children)}.merge(params)
      part = Part.new(parts: children)
      part.headers.add("Content-Type", Headers.format_parameters("multipart/#{subtype}", params))
      part
    end

    # A random boundary that does not occur in the bodies of *children*.
    private def unique_boundary(children : Array(Part)) : String
      loop do
        boundary = "=_#{Random::Secure.hex(16)}"
        return boundary unless children.any? { |child| contains?(child, boundary) }
      end
    end

    private def contains?(part : Part, boundary : String) : Bool
      part.all_parts.any? { |child| String.new(child.body).includes?(boundary) }
    end

    # Applies the transfer encoding. Only text parts are ever quoted-printable.
    private def encode(data : Bytes, encoding : String) : Bytes
      case encoding
      when "base64"           then Encoding.base64_encode(data).to_slice
      when "quoted-printable" then Encoding.qp_encode(data, text: true).to_slice
      else                         data
      end
    end

    private def add_addresses(
      headers : Headers,
      name : String,
      addresses : Array(Address),
    ) : Nil
      headers.add(name, Address.format_list(addresses)) unless addresses.empty?
    end

    private def to_addresses(items : Enumerable) : Array(Address)
      items.flat_map do |item|
        case item
        when Address then [item]
        when String  then Address.parse_list(item)
        else              item.to_a
        end
      end
    end

    private def generate_id : String
      domain = @from.first?.try(&.email.partition('@')[2].presence) || "localhost"
      "#{Random::Secure.hex(16)}@#{domain}"
    end

    private def strip_id(id : String) : String
      id.strip.lchop('<').rchop('>')
    end
  end
end
