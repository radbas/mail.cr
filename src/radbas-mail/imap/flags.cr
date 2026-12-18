module Radbas::Mail::IMAP
  # Standard system flags (RFC 3501 §2.3.2). Flags are plain strings everywhere.
  module Flags
    SEEN     = "\\Seen"
    ANSWERED = "\\Answered"
    FLAGGED  = "\\Flagged"
    DELETED  = "\\Deleted"
    DRAFT    = "\\Draft"
    RECENT   = "\\Recent"
  end

  # How `Client#uid_store` changes flags.
  enum StoreMode
    Add
    Remove
    Replace

    # The prefix of the STORE item: `+FLAGS`, `-FLAGS` or `FLAGS`.
    def prefix : String
      case self
      in .add?     then "+"
      in .remove?  then "-"
      in .replace? then ""
      end
    end
  end
end
