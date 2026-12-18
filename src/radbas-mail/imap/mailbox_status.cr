require "./decode"
require "./sequence_set"

module Radbas::Mail::IMAP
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
    def self.from_select(
      name : String,
      untagged : Array(Untagged),
      tagged : Tagged,
    ) : self
      status = new(name)
      untagged.each do |response|
        case response.name
        when "EXISTS" then status.exists = response.number
        when "RECENT" then status.recent = response.number
        when "FLAGS"  then status.flags = Decode.strings(response.data[0]?)
        when "OK"     then response.code.try { |code| status.apply_select_code(code) }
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

    # Applies a response code of an untagged OK sent during SELECT.
    protected def apply_select_code(code : ResponseCode) : Nil
      number = code.number
      case code.name
      when "UNSEEN"         then @first_unseen = number.try &.to_u32
      when "UIDNEXT"        then @uid_next = number.try &.to_u32
      when "UIDVALIDITY"    then @uid_validity = number.try &.to_u32
      when "HIGHESTMODSEQ"  then @highest_modseq = number
      when "NOMODSEQ"       then @no_modseq = true
      when "PERMANENTFLAGS" then @permanent_flags = Decode.strings(code.data[0]?)
      end
    end
  end

  # QRESYNC parameters for `Client#select` (RFC 7162): the cached UIDVALIDITY and
  # HIGHESTMODSEQ, and optionally the UIDs the client knows.
  record QResync,
    uid_validity : UInt32,
    modseq : UInt64,
    known_uids : SequenceSet? = nil
end
