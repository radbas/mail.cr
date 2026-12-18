require "./parser"
require "./utf7"

module Radbas::Mail::IMAP
  # Helpers that read typed values out of parsed `Value`s, leniently.
  private module Decode
    extend self

    def str(value : Value) : String?
      value.as?(String)
    end

    def list(value : Value) : Array(Value)
      value.as?(Array(Value)) || [] of Value
    end

    def u32(value : Value) : UInt32?
      value.as?(String).try &.to_u32?
    end

    def u64(value : Value) : UInt64?
      value.as?(String).try &.to_u64?
    end

    def strings(value : Value) : Array(String)
      list(value).compact_map(&.as?(String))
    end

    # A parameter list `("charset" "utf-8" ...)` as a hash with lowercased keys.
    def params(value : Value) : Hash(String, String)
      hash = {} of String => String
      list(value).each_slice(2) do |pair|
        if key = str(pair[0])
          hash[key.downcase] = str(pair[1]?) || ""
        end
      end
      hash
    end
  end

  # Standard system flags (RFC 3501 §2.3.2). Flags are plain strings everywhere.
  module Flags
    SEEN     = "\\Seen"
    ANSWERED = "\\Answered"
    FLAGGED  = "\\Flagged"
    DELETED  = "\\Deleted"
    DRAFT    = "\\Draft"
    RECENT   = "\\Recent"
  end

  # A message sequence number or UID set, such as `1:*` or `2,4:7`.
  #
  # ```
  # SequenceSet.new([1, 2, 3, 7]).to_s # => "1:3,7"
  # SequenceSet.new(5..).to_s          # => "5:*"
  # ```
  struct SequenceSet
    FORMAT = /\A(\d+|\*)(:(\d+|\*))?(,(\d+|\*)(:(\d+|\*))?)*\z/

    # The set in IMAP syntax.
    getter string : String

    # All messages: `1:*`.
    def self.all : self
      new("1:*")
    end

    def self.new(set : SequenceSet) : self
      set
    end

    # Parses and validates IMAP syntax.
    def initialize(@string : String)
      raise ArgumentError.new("Invalid sequence set: #{@string.inspect}") unless FORMAT.matches?(@string)
    end

    def initialize(number : Int)
      raise ArgumentError.new("Invalid sequence number: #{number}") unless number > 0
      @string = number.to_s
    end

    # An inclusive or exclusive range. An endless range ends at `*`.
    def initialize(range : Range)
      first = range.begin || raise ArgumentError.new("Sequence range needs a start")
      @string = if last = range.end
                  last -= 1 if range.excludes_end?
                  raise ArgumentError.new("Empty sequence range: #{range}") if last < first
                  first == last ? first.to_s : "#{first}:#{last}"
                else
                  "#{first}:*"
                end
    end

    # A list of numbers, compacted into ranges.
    def initialize(numbers : Enumerable(Int))
      sorted = numbers.to_a.sort.uniq!
      raise ArgumentError.new("Empty sequence set") if sorted.empty?
      raise ArgumentError.new("Invalid sequence number: #{sorted.first}") unless sorted.first > 0
      @string = String.build do |io|
        start = previous = sorted.first
        sorted.skip(1).each do |number|
          if number != previous + 1
            write_range(io, start, previous)
            io << ','
            start = number
          end
          previous = number
        end
        write_range(io, start, previous)
      end
    end

    # The ranges in order of appearance. `*` is not allowed here.
    def ranges : Array(Range(UInt32, UInt32))
      @string.split(',').map do |part|
        first, _, last = part.partition(':')
        a = first.to_u32? || raise ArgumentError.new("Cannot expand #{@string.inspect}")
        b = last.empty? ? a : (last.to_u32? || raise ArgumentError.new("Cannot expand #{@string.inspect}"))
        a <= b ? a..b : b..a
      end
    end

    # Expands the set into numbers, keeping the order of the ranges.
    def to_a : Array(UInt32)
      ranges.flat_map(&.to_a)
    end

    def includes?(number : Int) : Bool
      ranges.any?(&.includes?(number))
    end

    def to_s(io : IO) : Nil
      io << @string
    end

    private def write_range(io, first, last)
      io << first
      io << ':' << last if last != first
    end
  end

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

    def initialize(@name : String, @delimiter : String?, @attributes : Array(String))
    end

    # Builds a mailbox from a `* LIST` response. With `utf8` (UTF8=ACCEPT enabled)
    # names are not modified UTF-7.
    def self.from(response : Untagged, utf8 : Bool = false) : self
      data = response.data
      name = Decode.str(data[2]?) || raise ProtocolError.new("LIST without mailbox name")
      new(utf8 ? name : UTF7.decode(name), Decode.str(data[1]?), Decode.strings(data[0]?))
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

  # The state of a mailbox, from SELECT/EXAMINE or STATUS. Fields the server did not
  # report are `nil`.
  struct MailboxStatus
    property name : String
    # Number of messages (EXISTS, or MESSAGES from STATUS).
    property exists : UInt32?
    property recent : UInt32?
    # Number of unseen messages (STATUS only).
    property unseen : UInt32?
    # Sequence number of the first unseen message (`[UNSEEN n]` from SELECT).
    property first_unseen : UInt32?
    property uid_next : UInt32?
    property uid_validity : UInt32?
    property highest_modseq : UInt64?
    # Total size in octets (STATUS SIZE).
    property size : UInt64?
    # `[NOMODSEQ]`: the mailbox does not support mod-sequences.
    property? no_modseq : Bool = false
    property? read_only : Bool = false
    property flags : Array(String) = [] of String
    property permanent_flags : Array(String) = [] of String

    def initialize(@name : String)
    end

    # Builds the status from the responses of SELECT or EXAMINE.
    def self.from_select(name : String, untagged : Array(Untagged), tagged : Tagged) : self
      status = new(name)
      untagged.each do |response|
        case response.name
        when "EXISTS" then status.exists = response.number
        when "RECENT" then status.recent = response.number
        when "FLAGS"  then status.flags = Decode.strings(response.data[0]?)
        when "OK"
          next unless code = response.code
          case code.name
          when "UNSEEN"         then status.first_unseen = code.number.try &.to_u32
          when "UIDNEXT"        then status.uid_next = code.number.try &.to_u32
          when "UIDVALIDITY"    then status.uid_validity = code.number.try &.to_u32
          when "HIGHESTMODSEQ"  then status.highest_modseq = code.number
          when "NOMODSEQ"       then status.no_modseq = true
          when "PERMANENTFLAGS" then status.permanent_flags = Decode.strings(code.data[0]?)
          end
        end
      end
      status.read_only = tagged.code.try(&.name) == "READ-ONLY"
      status
    end

    # Builds the status from a `* STATUS name (MESSAGES 5 ...)` response.
    def self.from_status(name : String, response : Untagged) : self
      status = new(name)
      Decode.list(response.data[1]?).each_slice(2) do |pair|
        value = Decode.u64(pair[1]?)
        case Decode.str(pair[0]).try &.upcase
        when "MESSAGES"      then status.exists = value.try &.to_u32
        when "RECENT"        then status.recent = value.try &.to_u32
        when "UNSEEN"        then status.unseen = value.try &.to_u32
        when "UIDNEXT"       then status.uid_next = value.try &.to_u32
        when "UIDVALIDITY"   then status.uid_validity = value.try &.to_u32
        when "HIGHESTMODSEQ" then status.highest_modseq = value
        when "SIZE"          then status.size = value
        end
      end
      status
    end
  end

  # An ENVELOPE address. Strings are raw and may contain RFC 2047 encoded words.
  struct Address
    getter name : String?
    # The source route (obsolete, almost always `nil`).
    getter adl : String?
    getter mailbox : String?
    getter host : String?
    # The name of the group this address belongs to (`undisclosed: a@b, c@d;`).
    getter group : String?

    def initialize(@name : String?, @adl : String?, @mailbox : String?, @host : String?, @group : String? = nil)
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
          result << new(name, adl, mailbox, host, group)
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

    def initialize(@date, @subject, @from, @sender, @reply_to, @to, @cc, @bcc, @in_reply_to, @message_id)
    end

    def self.from(value : Value) : self
      data = Decode.list(value)
      new(
        Decode.str(data[0]?), Decode.str(data[1]?),
        Address.list(data[2]?), Address.list(data[3]?), Address.list(data[4]?),
        Address.list(data[5]?), Address.list(data[6]?), Address.list(data[7]?),
        Decode.str(data[8]?), Decode.str(data[9]?))
    end
  end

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

    def initialize(@type : String, @subtype : String, @params = {} of String => String)
    end

    # Parses a BODYSTRUCTURE (or BODY) value and assigns section numbers.
    def self.from(value : Value) : self
      node = parse(Decode.list(value))
      node.assign_section(node.multipart? ? "" : "1")
      node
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
      result = [] of BodyStructure
      each { |node| result << node if node.attachment? }
      result
    end

    protected def assign_section(section : String) : Nil
      @section = section
      prefix = section.empty? ? "" : "#{section}."
      @children.each_with_index { |child, index| child.assign_section("#{prefix}#{index + 1}") }
      @body.try { |body| body.assign_section(body.multipart? ? section : "#{section}.1") }
    end

    private def first_text(subtype : String) : BodyStructure?
      each do |node|
        return node if node.type == "text" && node.subtype == subtype && !node.attachment?
      end
      nil
    end

    # :nodoc:
    def self.parse(data : Array(Value)) : self
      if data.first?.is_a?(Array)
        children = data.take_while(&.is_a?(Array)).map { |child| parse(Decode.list(child)) }
        rest = data[children.size..]
        node = new("multipart", Decode.str(rest[0]?).try(&.downcase) || "mixed", Decode.params(rest[1]?))
        node.children.concat(children)
        node.extension(rest[2..]? || [] of Value)
        node
      else
        node = new(Decode.str(data[0]?).try(&.downcase) || "application",
          Decode.str(data[1]?).try(&.downcase) || "octet-stream", Decode.params(data[2]?))
        node.single(data)
        node
      end
    end

    protected def single(data : Array(Value)) : Nil
      @id = Decode.str(data[3]?)
      @description = Decode.str(data[4]?)
      @encoding = Decode.str(data[5]?).try &.downcase
      @size = Decode.u64(data[6]?)
      rest = data[7..]? || [] of Value
      if message? && rest[0]?.is_a?(Array) && rest[1]?.is_a?(Array)
        @envelope = Envelope.from(rest[0])
        @body = BodyStructure.parse(Decode.list(rest[1]))
        @lines = Decode.u64(rest[2]?)
        rest = rest[3..]? || [] of Value
      elsif @type == "text"
        @lines = Decode.u64(rest[0]?)
        rest = rest[1..]? || [] of Value
      end
      @md5 = Decode.str(rest[0]?)
      extension(rest[1..]? || [] of Value)
    end

    # Disposition, language and location (common to single and multipart extensions).
    protected def extension(data : Array(Value)) : Nil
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

  # One message from FETCH. Items not requested are `nil`.
  struct FetchResult
    # Message sequence number.
    getter seq : UInt32
    getter uid : UInt32?
    getter flags : Array(String)?
    getter envelope : Envelope?
    getter body_structure : BodyStructure?
    getter internal_date : Time?
    # RFC822.SIZE.
    getter size : UInt64?
    getter modseq : UInt64?
    # Body sections keyed by the item name as returned, uppercased: `BODY[]`,
    # `BODY[1.2]`, `BODY[HEADER.FIELDS (SUBJECT)]`, `BODY[]<0>`, `BINARY[1]`, `RFC822`.
    getter sections : Hash(String, Bytes) = {} of String => Bytes
    # All items, raw.
    getter items : Hash(String, Value)

    def initialize(@seq : UInt32, @items : Hash(String, Value))
      @items.each do |key, value|
        case key
        when "UID"                   then @uid = Decode.u32(value)
        when "FLAGS"                 then @flags = Decode.strings(value)
        when "ENVELOPE"              then @envelope = Envelope.from(value)
        when "BODYSTRUCTURE", "BODY" then @body_structure = BodyStructure.from(value)
        when "INTERNALDATE"          then @internal_date = parse_date(Decode.str(value))
        when "RFC822.SIZE"           then @size = Decode.u64(value)
        when "MODSEQ"                then @modseq = Decode.u64(Decode.list(value)[0]?)
        when .starts_with?("BODY["), .starts_with?("BINARY["), "RFC822", "RFC822.HEADER", "RFC822.TEXT"
          value.as?(String).try { |data| @sections[key] = data.to_slice }
        end
      end
    end

    # Item pairs from a FETCH response (`* 5 FETCH (UID 9 FLAGS (\Seen))`).
    def self.items(response : Untagged) : Hash(String, Value)
      hash = {} of String => Value
      Decode.list(response.data[0]?).each_slice(2) do |pair|
        Decode.str(pair[0]).try { |key| hash[key] = pair[1]? }
      end
      hash
    end

    def self.from(response : Untagged) : self
      new(response.number || 0_u32, items(response))
    end

    # The section `BODY[section]` (or `BINARY[section]`), for example `section("1.2")`.
    def section(section : String = "") : Bytes?
      @sections["BODY[#{section.upcase}]"]? || @sections["BINARY[#{section.upcase}]"]?
    end

    private def parse_date(text : String?) : Time?
      return unless text
      Time.parse(text.strip, "%d-%b-%Y %H:%M:%S %z", Time::Location::UTC)
    rescue Time::Format::Error
      nil
    end
  end

  # COPYUID data (UIDPLUS): `source[i]` was copied to `destination[i]`.
  record CopyUID, uid_validity : UInt32, source : Array(UInt32), destination : Array(UInt32) do
    def self.from(code : ResponseCode?) : self?
      return unless code && code.name == "COPYUID"
      validity = Decode.u32(code.data[0]?)
      source = Decode.str(code.data[1]?)
      destination = Decode.str(code.data[2]?)
      return unless validity && source && destination
      new(validity, SequenceSet.new(source).to_a, SequenceSet.new(destination).to_a)
    rescue ArgumentError
      nil
    end
  end

  # APPENDUID data (UIDPLUS).
  record AppendUID, uid_validity : UInt32, uid : UInt32 do
    def self.from(code : ResponseCode?) : self?
      return unless code && code.name == "APPENDUID"
      validity = Decode.u32(code.data[0]?)
      uid = Decode.str(code.data[1]?).try { |set| SequenceSet.new(set).to_a.first? }
      validity && uid ? new(validity, uid) : nil
    rescue ArgumentError
      nil
    end
  end

  # QRESYNC parameters for `Client#select` (RFC 7162): the cached UIDVALIDITY and
  # HIGHESTMODSEQ, and optionally the UIDs the client knows.
  record QResync, uid_validity : UInt32, modseq : UInt64, known_uids : SequenceSet? = nil

  # One NAMESPACE entry.
  record Namespace, prefix : String, delimiter : String?

  # The NAMESPACE response (RFC 2342).
  record Namespaces, personal : Array(Namespace), other : Array(Namespace), shared : Array(Namespace) do
    def self.from(response : Untagged) : self
      groups = (0..2).map do |index|
        Decode.list(response.data[index]?).map do |entry|
          fields = Decode.list(entry)
          Namespace.new(Decode.str(fields[0]?) || "", Decode.str(fields[1]?))
        end
      end
      new(groups[0], groups[1], groups[2])
    end
  end

  # How `Client#uid_store` changes flags.
  enum StoreMode
    Add
    Remove
    Replace
  end

  # The result of `Client#uid_store`: FETCH responses (unless silent) and the UIDs
  # that failed an `unchanged_since` check (`[MODIFIED ...]`).
  record StoreResult, fetched : Array(FetchResult), modified : Array(UInt32)

  # A server-pushed change, delivered to `Client#on_event` callbacks.
  abstract struct Event
    # `* n EXISTS`: the mailbox now has `count` messages.
    struct Exists < Event
      getter count : UInt32

      def initialize(@count : UInt32)
      end
    end

    # `* n EXPUNGE`: message `seq` was removed; later sequence numbers shift down.
    struct Expunge < Event
      getter seq : UInt32

      def initialize(@seq : UInt32)
      end
    end

    # `* VANISHED [(EARLIER)] uids` (QRESYNC). `earlier` is true for the resync
    # report after SELECT/FETCH, false for live expunges.
    struct Vanished < Event
      getter uids : SequenceSet
      getter? earlier : Bool

      def initialize(@uids : SequenceSet, @earlier : Bool)
      end
    end

    # A FETCH response carrying FLAGS.
    struct FlagsChanged < Event
      getter seq : UInt32
      getter uid : UInt32?
      getter flags : Array(String)
      getter modseq : UInt64?

      def initialize(@seq : UInt32, @uid : UInt32?, @flags : Array(String), @modseq : UInt64?)
      end
    end

    # A response with the `[ALERT]` code; the text must be shown to the user.
    struct Alert < Event
      getter text : String

      def initialize(@text : String)
      end
    end

    # `* BYE`: the server is closing the connection.
    struct Bye < Event
      getter text : String

      def initialize(@text : String)
      end
    end

    # The connection is gone. `error` is `nil` after `Client#logout` or `Client#close`.
    struct Disconnected < Event
      getter error : Exception?

      def initialize(@error : Exception?)
      end
    end

    # The event for a response, if it is one.
    def self.from(response : Response) : Event?
      if response.is_a?(Tagged)
        return response.code.try(&.name) == "ALERT" ? Alert.new(response.text) : nil
      end
      return unless response.is_a?(Untagged)
      case response.name
      when "EXISTS"   then response.number.try { |number| Exists.new(number) }
      when "EXPUNGE"  then response.number.try { |number| Expunge.new(number) }
      when "BYE"      then Bye.new(response.text)
      when "VANISHED" then vanished(response)
      when "FETCH"    then flags_changed(response)
      when "OK", "NO", "BAD"
        response.code.try(&.name) == "ALERT" ? Alert.new(response.text) : nil
      end
    rescue ArgumentError
      nil
    end

    private def self.vanished(response : Untagged) : Vanished?
      earlier = Decode.strings(response.data[0]?).any? { |tag| tag.upcase == "EARLIER" }
      Decode.str(response.data.last?).try { |set| Vanished.new(SequenceSet.new(set), earlier) }
    end

    private def self.flags_changed(response : Untagged) : FlagsChanged?
      items = FetchResult.items(response)
      return unless items.has_key?("FLAGS")
      modseq = Decode.u64(Decode.list(items["MODSEQ"]?)[0]?)
      FlagsChanged.new(response.number || 0_u32, Decode.u32(items["UID"]?), Decode.strings(items["FLAGS"]), modseq)
    end
  end
end
