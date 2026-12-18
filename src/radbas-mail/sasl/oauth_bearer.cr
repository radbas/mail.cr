require "./mechanism"

module Radbas::Mail::SASL
  # RFC 7628 OAUTHBEARER. The access token is supplied by the caller.
  class OAuthBearer < Mechanism
    def initialize(
      @username : String,
      @token : String,
      @host : String? = nil,
      @port : Int32? = nil,
    )
    end

    def name : String
      "OAUTHBEARER"
    end

    def initial_response : String?
      String.build do |io|
        io << "n,a=" << saslname(@username) << ",\u0001"
        @host.try { |host| io << "host=" << host << '\u0001' }
        @port.try { |port| io << "port=" << port << '\u0001' }
        io << "auth=Bearer " << @token << "\u0001\u0001"
      end
    end

    # On failure the server sends a JSON error challenge; RFC 7628 §3.2.3 requires
    # the client to answer it with a single %x01.
    def respond(challenge : String) : String
      "\u0001"
    end

    private def saslname(value : String) : String
      value.gsub('=', "=3D").gsub(',', "=2C")
    end
  end
end
