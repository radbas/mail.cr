require "./decode"
require "./envelope"
require "./body_structure"

module Radbas::Mail::IMAP
  # One message from FETCH. Items not requested are `nil`.
  struct FetchResult
    private INTERNAL_DATE_FORMAT = "%d-%b-%Y %H:%M:%S %z"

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
        when "MODSEQ"                then @modseq = FetchResult.modseq(value)
        else
          value.as?(String).try { |data| @sections[key] = data.to_slice } if section_key?(key)
        end
      end
    end

    def self.from(response : Untagged) : self
      new(response.number || 0_u32, items(response))
    end

    # Item pairs from a FETCH response (`* 5 FETCH (UID 9 FLAGS (\Seen))`).
    def self.items(response : Untagged) : Hash(String, Value)
      hash = {} of String => Value
      Decode.list(response.data[0]?).each_slice(2) do |pair|
        Decode.str(pair[0]).try { |key| hash[key] = pair[1]? }
      end
      hash
    end

    # :nodoc:
    # The value of a `MODSEQ (n)` item.
    def self.modseq(value : Value) : UInt64?
      Decode.u64(Decode.list(value)[0]?)
    end

    # The section `BODY[section]` (or `BINARY[section]`), for example `section("1.2")`.
    def section(section : String = "") : Bytes?
      @sections["BODY[#{section.upcase}]"]? || @sections["BINARY[#{section.upcase}]"]?
    end

    private def section_key?(key : String) : Bool
      key.starts_with?("BODY[") ||
        key.starts_with?("BINARY[") ||
        key.in?("RFC822", "RFC822.HEADER", "RFC822.TEXT")
    end

    private def parse_date(text : String?) : Time?
      return unless text
      Time.parse(
        text.strip,
        INTERNAL_DATE_FORMAT,
        Time::Location::UTC,
      )
    rescue Time::Format::Error
      nil
    end
  end

  # The result of `Client#uid_store`: FETCH responses (unless silent) and the UIDs
  # that failed an `unchanged_since` check (`[MODIFIED ...]`).
  record StoreResult, fetched : Array(FetchResult), modified : Array(UInt32)
end
