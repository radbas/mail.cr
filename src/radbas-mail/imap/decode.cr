require "./response"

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
end
