require "./mechanism"

module Radbas::Mail::SASL
  # Google/Microsoft XOAUTH2. The access token is supplied by the caller.
  class XOAuth2 < Mechanism
    def initialize(@username : String, @token : String)
    end

    def name : String
      "XOAUTH2"
    end

    def initial_response : String?
      "user=#{@username}\u0001auth=Bearer #{@token}\u0001\u0001"
    end

    # On failure the server sends a JSON error challenge; an empty response
    # makes it finish the exchange with a tagged error.
    def respond(challenge : String) : String
      ""
    end
  end
end
