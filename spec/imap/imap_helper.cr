# Loads only the foundation layer and IMAP, so `crystal spec spec/imap` compiles in isolation.
require "../support/foundation_helper"
require "../../src/radbas-mail/imap/**"

include Radbas::Mail

# Parses one response from raw wire data.
def parse_response(data : String) : IMAP::Response
  a, b = UNIXSocket.pair
  b << data
  b.flush
  IMAP::Parser.new(Transport::Connection.new(a)).read
end
