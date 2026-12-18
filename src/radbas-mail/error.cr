module Radbas::Mail
  # Base class of all errors raised by this library.
  class Error < Exception
  end

  # Socket or TLS failure, timeout or unexpected EOF. The connection is closed afterwards.
  class ConnectionError < Error
  end

  # The server sent something that could not be parsed.
  class ProtocolError < Error
  end

  # SASL authentication failed.
  class AuthenticationError < Error
  end
end
