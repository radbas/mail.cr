module Radbas::Mail::SASL
  # A SASL mechanism. Challenges and responses are plain (not Base64-encoded) strings;
  # Base64 framing is done by the protocol clients.
  abstract class Mechanism
    # The IANA mechanism name, for example `PLAIN`.
    abstract def name : String

    # The response sent along with the AUTH/AUTHENTICATE command, or `nil` if the
    # mechanism waits for the first server challenge.
    def initial_response : String?
      nil
    end

    # Answers a server challenge.
    abstract def respond(challenge : String) : String
  end
end
