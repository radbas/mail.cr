require "./mechanism"

module Radbas::Mail::SASL
  # The non-standard LOGIN mechanism (draft-murchison-sasl-login).
  # The first challenge is answered with the username, the second with the password.
  class Login < Mechanism
    @step = 0

    def initialize(@username : String, @password : String)
    end

    def name : String
      "LOGIN"
    end

    def respond(challenge : String) : String
      @step += 1
      case @step
      when 1 then @username
      when 2 then @password
      else        ""
      end
    end
  end
end
