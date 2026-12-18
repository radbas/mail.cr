require "./decode"
require "./utf7"

module Radbas::Mail::IMAP
  # A mailbox role from SPECIAL-USE (RFC 6154).
  enum SpecialUse
    All
    Archive
    Drafts
    Flagged
    Junk
    Sent
    Trash
  end

  # A LIST result.
  struct Mailbox
    # The decoded name (UTF-8). Pass it back unchanged to `Client#select` and others.
    getter name : String
    # The hierarchy delimiter, or `nil` for a flat namespace.
    getter delimiter : String?
    # Attributes as sent, for example `\HasNoChildren` or `\Sent`.
    getter attributes : Array(String)

    def initialize(
      @name : String,
      @delimiter : String?,
      @attributes : Array(String),
    )
    end

    # Builds a mailbox from a `* LIST` response. With `utf8` (UTF8=ACCEPT enabled)
    # names are not modified UTF-7.
    def self.from(response : Untagged, utf8 : Bool = false) : self
      data = response.data
      name = Decode.str(data[2]?) || raise ProtocolError.new("LIST without mailbox name")
      new(
        utf8 ? name : UTF7.decode(name),
        Decode.str(data[1]?),
        Decode.strings(data[0]?),
      )
    end

    def attribute?(name : String) : Bool
      @attributes.any? { |attribute| attribute.compare(name, case_insensitive: true) == 0 }
    end

    # The SPECIAL-USE role, if any.
    def special_use : SpecialUse?
      @attributes.each do |attribute|
        next unless attribute.starts_with?('\\')
        if role = SpecialUse.parse?(attribute[1..])
          return role
        end
      end
      nil
    end

    def selectable? : Bool
      !attribute?("\\Noselect") && !attribute?("\\NonExistent")
    end

    def inbox? : Bool
      @name.compare("INBOX", case_insensitive: true) == 0
    end
  end
end
