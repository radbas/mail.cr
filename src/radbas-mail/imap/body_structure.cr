require "./decode"
require "./envelope"

module Radbas::Mail::IMAP
  # A parsed BODYSTRUCTURE node. Multipart nodes have `children`; a message/rfc822
  # part has the embedded `envelope` and `body`.
  #
  # Each node knows its `section` for `Client#uid_fetch_section`: `"1.2"` for the second
  # child of the first part. A multipart root has the empty section (the whole body).
  #
  # Parsing is lenient: missing extension data, NIL vs "" and odd dispositions from
  # real-world servers are accepted.
  class BodyStructure
    # Lowercased media type, for example `text` or `multipart`.
    getter type : String
    # Lowercased subtype, for example `plain` or `mixed`.
    getter subtype : String
    # Content-Type parameters with lowercased names (`charset`, `boundary`, `name`).
    getter params : Hash(String, String)
    getter children : Array(BodyStructure) = [] of BodyStructure
    getter section : String = ""
    getter id : String?
    getter description : String?
    # Lowercased Content-Transfer-Encoding, for example `base64`.
    getter encoding : String?
    # Size in octets of the (encoded) body.
    getter size : UInt64?
    # Lines of text/* and message/rfc822 parts.
    getter lines : UInt64?
    getter md5 : String?
    # Lowercased disposition type, for example `attachment` or `inline`.
    getter disposition : String?
    # Content-Disposition parameters with lowercased names (`filename`).
    getter disposition_params : Hash(String, String) = {} of String => String
    getter language : Array(String) = [] of String
    getter location : String?
    # Envelope of an embedded message/rfc822.
    getter envelope : Envelope?
    # Body of an embedded message/rfc822.
    getter body : BodyStructure?

    def initialize(
      @type : String,
      @subtype : String,
      @params = {} of String => String,
    )
    end

    # Parses a BODYSTRUCTURE (or BODY) value and assigns section numbers.
    def self.from(value : Value) : self
      node = parse(Decode.list(value))
      node.assign_section(node.multipart? ? "" : "1")
      node
    end

    # :nodoc:
    # Builds the node tree, without section numbers.
    def self.parse(data : Array(Value)) : self
      data.first?.is_a?(Array) ? parse_multipart(data) : parse_single(data)
    end

    def multipart? : Bool
      @type == "multipart"
    end

    def message? : Bool
      @type == "message" && @subtype.in?("rfc822", "global")
    end

    # `type/subtype`.
    def mime_type : String
      "#{@type}/#{@subtype}"
    end

    # The filename from the disposition or the `name` parameter, raw (it may be
    # RFC 2231/2047 encoded).
    def filename : String?
      @disposition_params["filename"]? || @params["name"]?
    end

    def attachment? : Bool
      return false if multipart?
      @disposition == "attachment" || (!filename.nil? && @disposition != "inline")
    end

    # Yields this node and all nodes below it, depth-first. Embedded messages are not
    # entered (the message/rfc822 node itself is yielded).
    def each(& : BodyStructure ->) : Nil
      nodes.each { |node| yield node }
    end

    # This node and all nodes below it, depth-first (see `#each`).
    def nodes : Array(BodyStructure)
      [self] + @children.flat_map(&.nodes)
    end

    # Finds the node with the given section, including inside embedded messages.
    def find(section : String) : BodyStructure?
      return self if @section == section && !multipart?
      @children.each { |child| child.find(section).try { |node| return node } }
      @body.try &.find(section)
    end

    # The first text/plain part that is not an attachment.
    def text_part : BodyStructure?
      first_text("plain")
    end

    # The first text/html part that is not an attachment.
    def html_part : BodyStructure?
      first_text("html")
    end

    # All attachment leaves (not entering embedded messages).
    def attachments : Array(BodyStructure)
      nodes.select(&.attachment?)
    end

    protected def assign_section(section : String) : Nil
      @section = section
      prefix = section.empty? ? "" : "#{section}."
      @children.each_with_index { |child, index| child.assign_section("#{prefix}#{index + 1}") }
      @body.try { |body| body.assign_section(body.multipart? ? section : "#{section}.1") }
    end

    private def first_text(subtype : String) : BodyStructure?
      nodes.find { |node| node.type == "text" && node.subtype == subtype && !node.attachment? }
    end

    private def self.parse_multipart(data : Array(Value)) : self
      children = data.take_while(&.is_a?(Array)).map { |child| parse(Decode.list(child)) }
      rest = data.skip(children.size)
      node = new(
        "multipart",
        Decode.str(rest[0]?).try(&.downcase) || "mixed",
        Decode.params(rest[1]?),
      )
      node.children.concat(children)
      node.parse_extension(rest.skip(2))
      node
    end

    private def self.parse_single(data : Array(Value)) : self
      node = new(
        Decode.str(data[0]?).try(&.downcase) || "application",
        Decode.str(data[1]?).try(&.downcase) || "octet-stream",
        Decode.params(data[2]?),
      )
      node.parse_fields(data)
      node
    end

    # The fields of a non-multipart body, after type, subtype and parameters.
    protected def parse_fields(data : Array(Value)) : Nil
      @id = Decode.str(data[3]?)
      @description = Decode.str(data[4]?)
      @encoding = Decode.str(data[5]?).try &.downcase
      @size = Decode.u64(data[6]?)
      rest = data.skip(7)
      if message? && rest[0]?.is_a?(Array) && rest[1]?.is_a?(Array)
        @envelope = Envelope.from(rest[0])
        @body = BodyStructure.parse(Decode.list(rest[1]))
        @lines = Decode.u64(rest[2]?)
        rest = rest.skip(3)
      elsif @type == "text"
        @lines = Decode.u64(rest[0]?)
        rest = rest.skip(1)
      end
      @md5 = Decode.str(rest[0]?)
      parse_extension(rest.skip(1))
    end

    # Disposition, language and location (common to single and multipart extensions).
    protected def parse_extension(data : Array(Value)) : Nil
      case disposition = data[0]?
      when String
        @disposition = disposition.downcase
      when Array
        @disposition = Decode.str(disposition[0]?).try &.downcase
        @disposition_params = Decode.params(disposition[1]?)
      end
      case language = data[1]?
      when String then @language = [language]
      when Array  then @language = Decode.strings(language)
      end
      @location = Decode.str(data[2]?)
    end
  end
end
