require "./decode"
require "./sequence_set"
require "./fetch_result"

module Radbas::Mail::IMAP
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

      def initialize(
        @seq : UInt32,
        @uid : UInt32?,
        @flags : Array(String),
        @modseq : UInt64?,
      )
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
      case response
      when Tagged   then alert(response)
      when Untagged then from_untagged(response)
      end
    rescue ArgumentError
      nil
    end

    private def self.from_untagged(response : Untagged) : Event?
      case response.name
      when "EXISTS"          then response.number.try { |number| Exists.new(number) }
      when "EXPUNGE"         then response.number.try { |number| Expunge.new(number) }
      when "BYE"             then Bye.new(response.text)
      when "VANISHED"        then vanished(response)
      when "FETCH"           then flags_changed(response)
      when "OK", "NO", "BAD" then alert(response)
      end
    end

    private def self.alert(response : Tagged | Untagged) : Alert?
      Alert.new(response.text) if response.code.try(&.name) == "ALERT"
    end

    private def self.vanished(response : Untagged) : Vanished?
      earlier = Decode.strings(response.data[0]?).any? { |tag| tag.upcase == "EARLIER" }
      Decode.str(response.data.last?).try { |set| Vanished.new(SequenceSet.new(set), earlier) }
    end

    private def self.flags_changed(response : Untagged) : FlagsChanged?
      items = FetchResult.items(response)
      return unless items.has_key?("FLAGS")
      FlagsChanged.new(
        seq: response.number || 0_u32,
        uid: Decode.u32(items["UID"]?),
        flags: Decode.strings(items["FLAGS"]),
        modseq: FetchResult.modseq(items["MODSEQ"]?),
      )
    end
  end
end
