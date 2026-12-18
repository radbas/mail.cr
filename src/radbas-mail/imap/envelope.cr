require "./decode"

module Radbas::Mail::IMAP
  # An ENVELOPE address. Strings are raw and may contain RFC 2047 encoded words.
  struct Address
    getter name : String?
    # The source route (obsolete, almost always `nil`).
    getter adl : String?
    getter mailbox : String?
    getter host : String?
    # The name of the group this address belongs to (`undisclosed: a@b, c@d;`).
    getter group : String?

    def initialize(
      @name : String?,
      @adl : String?,
      @mailbox : String?,
      @host : String?,
      @group : String? = nil,
    )
    end

    # `mailbox@host`, or just the mailbox if the host is missing.
    def email : String?
      return unless mailbox = @mailbox
      (host = @host) ? "#{mailbox}@#{host}" : mailbox
    end

    # Parses an address list, flattening groups: group markers are removed and the
    # members carry the group name in `group`.
    def self.list(value : Value) : Array(Address)
      group = nil
      result = [] of Address
      Decode.list(value).each do |entry|
        fields = Decode.list(entry).map { |field| Decode.str(field) }
        name, adl, mailbox, host = fields[0]?, fields[1]?, fields[2]?, fields[3]?
        if host.nil? && mailbox
          group = mailbox # group start: (NIL NIL "group" NIL)
        elsif host.nil?
          group = nil # group end: (NIL NIL NIL NIL)
        else
          result << new(
            name,
            adl,
            mailbox,
            host,
            group,
          )
        end
      end
      result
    end
  end

  # A parsed ENVELOPE. Strings are raw: `subject` and address names may contain
  # RFC 2047 encoded words, which the application decodes (for example with MIME).
  struct Envelope
    getter date : String?
    getter subject : String?
    getter from : Array(Address)
    getter sender : Array(Address)
    getter reply_to : Array(Address)
    getter to : Array(Address)
    getter cc : Array(Address)
    getter bcc : Array(Address)
    getter in_reply_to : String?
    getter message_id : String?

    def initialize(
      @date : String?,
      @subject : String?,
      @from : Array(Address),
      @sender : Array(Address),
      @reply_to : Array(Address),
      @to : Array(Address),
      @cc : Array(Address),
      @bcc : Array(Address),
      @in_reply_to : String?,
      @message_id : String?,
    )
    end

    def self.from(value : Value) : self
      data = Decode.list(value)
      new(
        date: Decode.str(data[0]?),
        subject: Decode.str(data[1]?),
        from: Address.list(data[2]?),
        sender: Address.list(data[3]?),
        reply_to: Address.list(data[4]?),
        to: Address.list(data[5]?),
        cc: Address.list(data[6]?),
        bcc: Address.list(data[7]?),
        in_reply_to: Decode.str(data[8]?),
        message_id: Decode.str(data[9]?),
      )
    end
  end
end
