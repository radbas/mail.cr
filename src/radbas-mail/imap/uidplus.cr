require "./decode"
require "./sequence_set"

module Radbas::Mail::IMAP
  # COPYUID data (UIDPLUS): `source[i]` was copied to `destination[i]`.
  record CopyUID,
    uid_validity : UInt32,
    source : Array(UInt32),
    destination : Array(UInt32) do
    def self.from(code : ResponseCode?) : self?
      return unless code && code.name == "COPYUID"
      validity = Decode.u32(code.data[0]?)
      source = Decode.str(code.data[1]?)
      destination = Decode.str(code.data[2]?)
      return unless validity && source && destination
      new(
        validity,
        SequenceSet.new(source).to_a,
        SequenceSet.new(destination).to_a,
      )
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
end
