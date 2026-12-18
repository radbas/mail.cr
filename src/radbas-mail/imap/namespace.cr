require "./decode"

module Radbas::Mail::IMAP
  # One NAMESPACE entry.
  record Namespace, prefix : String, delimiter : String?

  # The NAMESPACE response (RFC 2342).
  record Namespaces,
    personal : Array(Namespace),
    other : Array(Namespace),
    shared : Array(Namespace) do
    def self.from(response : Untagged) : self
      new(
        group(response.data[0]?),
        group(response.data[1]?),
        group(response.data[2]?),
      )
    end

    private def self.group(value : Value) : Array(Namespace)
      Decode.list(value).map do |entry|
        fields = Decode.list(entry)
        Namespace.new(Decode.str(fields[0]?) || "", Decode.str(fields[1]?))
      end
    end
  end
end
