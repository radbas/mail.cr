require "./part"
require "./address"

module Radbas::Mail::MIME
  # An RFC 5322 message: a top-level `Part` with typed header accessors.
  #
  # Build one with `Builder`, parse one with `Message.parse`. `#to_s` never writes Bcc.
  class Message < Part
    MONTHS = %w[jan feb mar apr may jun jul aug sep oct nov dec]

    # Obsolete RFC 5322 zone names, in hours from UTC.
    ZONES = {
      "ut"  => 0,
      "utc" => 0,
      "gmt" => 0,
      "z"   => 0,
      "est" => -5,
      "edt" => -4,
      "cst" => -6,
      "cdt" => -5,
      "mst" => -7,
      "mdt" => -6,
      "pst" => -8,
      "pdt" => -7,
    }

    # The decoded Subject, or `nil` if there is none.
    def subject : String?
      value = headers["Subject"]?
      return unless value
      problems = [] of String
      subject = EncodedWord.decode(value, problems)
      warn(problems)
      subject
    end

    def from : Array(Address)
      addresses("From")
    end

    def sender : Array(Address)
      addresses("Sender")
    end

    def reply_to : Array(Address)
      addresses("Reply-To")
    end

    def to : Array(Address)
      addresses("To")
    end

    def cc : Array(Address)
      addresses("Cc")
    end

    def bcc : Array(Address)
      addresses("Bcc")
    end

    # The Date header, or `nil` if it is missing or unparseable (with a warning).
    def date : Time?
      value = headers["Date"]?
      return unless value
      date = Message.parse_date(value)
      warn(["unparseable Date: #{value}"]) unless date
      date
    end

    # The Message-ID without angle brackets.
    def message_id : String?
      Message.parse_ids(headers["Message-ID"]? || "").first?
    end

    # The first In-Reply-To message ID, without angle brackets.
    def in_reply_to : String?
      Message.parse_ids(headers["In-Reply-To"]? || "").first?
    end

    # The References message IDs, oldest first, without angle brackets.
    def references : Array(String)
      Message.parse_ids(headers["References"]? || "")
    end

    # The first inline `text/plain` part, or `nil`. Embedded messages are not searched.
    def text_body : Part?
      find_body("text/plain")
    end

    # The first inline `text/html` part, or `nil`. Embedded messages are not searched.
    def html_body : Part?
      find_body("text/html")
    end

    # All parts listed as attachments (see `Part#attachment?`), except the text and
    # HTML bodies. `message/rfc822` parts are attachments; their `#message` holds the
    # parsed content.
    def attachments : Array(Part)
      bodies = {text_body, html_body}
      list = [] of Part
      each_part { |part| list << part if part.attachment? && !bodies.any?(&.same?(part)) }
      list
    end

    # The part with the given Content-ID (with or without angle brackets), for resolving
    # `cid:` references in HTML.
    def find_by_content_id(id : String) : Part?
      id = id.strip.lchop("cid:").lchop('<').rchop('>')
      each_part { |part| return part if part.content_id == id }
      nil
    end

    # The SMTP envelope sender: the Sender address, else the first From address.
    def envelope_from : String?
      (sender.first? || from.first?).try &.email
    end

    # The SMTP envelope recipients: To, Cc and Bcc addresses, without duplicates.
    def envelope_recipients : Array(String)
      (to + cc + bcc).map(&.email).uniq!(&.downcase)
    end

    # Serializes the message with CRLF line endings, without any Bcc header.
    def to_s(io : IO) : Nil
      write(io, except: {"Bcc"})
    end

    # Extracts `<id>` tokens from a header value, falling back to whitespace-separated
    # words when there are no angle brackets.
    def self.parse_ids(value : String) : Array(String)
      ids = value.scan(/<([^>]*)>/).compact_map(&.[1].strip.presence)
      ids = value.split.reject(&.empty?) if ids.empty? && !value.includes?('<')
      ids
    end

    # Parses an RFC 5322 date leniently: optional weekday and seconds, two-digit years,
    # obsolete and missing zones (read as UTC), comments, and asctime order.
    def self.parse_date(value : String) : Time?
      day = month = year = nil
      hour = minute = second = 0
      offset = 0
      value.gsub(/\([^)]*\)/, " ").downcase.split(/[\s,]+/).each do |token|
        if token.includes?(':')
          hour, minute, second = parse_clock(token) || return
        elsif zone = parse_zone(token)
          offset = zone
        elsif found = parse_month(token)
          month = found
        elsif number = token.to_i?
          if day.nil?
            day = number
          else
            year ||= number
          end
        end
      end
      return unless day && month && year
      Time.local(
        full_year(year),
        month,
        day,
        hour,
        minute,
        second,
        location: Time::Location.fixed(offset),
      )
    rescue ArgumentError
      nil
    end

    # `hh:mm[:ss]` as hour, minute and second.
    private def self.parse_clock(token : String) : {Int32, Int32, Int32}?
      clock = token.split(':').map { |part| part.to_i? || return }
      return if clock.size < 2
      {clock[0], clock[1], clock[2]? || 0}
    end

    # A numeric (`+hhmm`) or named zone as offset in seconds.
    private def self.parse_zone(token : String) : Int32?
      if token.matches?(/\A[+-]\d{4}\z/)
        (token[1, 2].to_i * 3600 + token[3, 2].to_i * 60) * (token[0] == '-' ? -1 : 1)
      elsif zone = ZONES[token]?
        zone * 3600
      end
    end

    # Expands a two- or three-digit year (RFC 5322 obsolete syntax).
    private def self.full_year(year : Int32) : Int32
      return year if year >= 1000
      year + (year < 50 ? 2000 : 1900)
    end

    # The month number (1-12) of a month name or abbreviation.
    private def self.parse_month(token : String) : Int32?
      return if token.size < 3
      MONTHS.index { |name| token.starts_with?(name) }.try(&.+(1))
    end

    private def addresses(name : String) : Array(Address)
      headers.all(name).flat_map { |value| Address.parse_list(value) }
    end

    private def find_body(type : String) : Part?
      each_part do |part|
        return part if part.content_type == type && part.disposition != "attachment"
      end
      nil
    end
  end
end
