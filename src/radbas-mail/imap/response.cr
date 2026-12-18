require "../error"

module Radbas::Mail::IMAP
  # A parsed protocol value: an atom or string (quoted or literal), `nil` for NIL,
  # or a parenthesized list. Numbers are atoms and stay strings.
  alias Value = String? | Array(Value)

  # Completion status of a tagged or untagged status response.
  enum Status
    OK
    NO
    BAD
    PREAUTH
    BYE
  end

  # A response code such as `[UIDNEXT 4392]`. `name` is uppercased; `data` holds the
  # parsed arguments of known codes, or the raw text of unknown codes as one string.
  struct ResponseCode
    getter name : String
    getter data : Array(Value)

    def initialize(@name : String, @data : Array(Value) = [] of Value)
    end

    # The first argument as a number, for codes like UIDNEXT or HIGHESTMODSEQ.
    def number : UInt64?
      @data.first?.as?(String).try &.to_u64?
    end

    def to_s(io : IO) : Nil
      io << '[' << @name
      @data.each { |value| io << ' ' << value.inspect }
      io << ']'
    end
  end

  # Any server response.
  abstract struct Response
  end

  # A tagged completion: `a1 OK [READ-WRITE] SELECT completed`.
  struct Tagged < Response
    getter tag : String
    getter status : Status
    getter code : ResponseCode?
    getter text : String

    def initialize(
      @tag : String,
      @status : Status,
      @code : ResponseCode?,
      @text : String,
    )
    end

    def ok? : Bool
      @status.ok?
    end
  end

  # An untagged response: `* 23 EXISTS`, `* 5 FETCH (...)`, `* OK [UIDNEXT 5] ...`,
  # `* CAPABILITY ...`, `* LIST (...) "/" INBOX` and so on.
  struct Untagged < Response
    # The uppercased response name, for example `EXISTS`, `FETCH`, `OK` or `LIST`.
    getter name : String
    # The leading number of `* 23 EXISTS` and `* 5 FETCH`.
    getter number : UInt32?
    # The values after the name (empty for status responses).
    getter data : Array(Value)
    # The response code of OK/NO/BAD/PREAUTH/BYE.
    getter code : ResponseCode?
    # The human-readable text of OK/NO/BAD/PREAUTH/BYE.
    getter text : String

    def initialize(
      @name : String,
      @number : UInt32? = nil,
      @data : Array(Value) = [] of Value,
      @code : ResponseCode? = nil,
      @text : String = "",
    )
    end
  end

  # A command continuation request: `+ Ready for literal data`. For AUTHENTICATE,
  # `text` is the Base64-encoded challenge.
  struct Continuation < Response
    getter text : String

    def initialize(@text : String)
    end
  end

  # A tagged NO or BAD completion. The session stays usable.
  class CommandError < Error
    getter response : Tagged

    def initialize(@response : Tagged)
      super([@response.status, @response.code, @response.text].compact.join(' ').strip)
    end
  end
end
