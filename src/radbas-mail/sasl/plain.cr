require "./mechanism"

module Radbas::Mail::SASL
  # RFC 4616 PLAIN.
  class Plain < Mechanism
    def initialize(
      @username : String,
      @password : String,
      @authzid : String = "",
    )
    end

    def name : String
      "PLAIN"
    end

    def initial_response : String?
      credentials
    end

    # Used when the server did not accept an initial response and sent an empty challenge.
    def respond(challenge : String) : String
      credentials
    end

    private def credentials : String
      "#{@authzid}\0#{@username}\0#{@password}"
    end
  end
end
