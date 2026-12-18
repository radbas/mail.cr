require "./smtp_helper"
require "log/spec"

private class EmptyInitial < SASL::Mechanism
  def name : String
    "TEST"
  end

  def initial_response : String?
    ""
  end

  def respond(challenge : String) : String
    ""
  end
end

private class FailingIO < IO
  def read(slice : Bytes) : Int32
    raise "disk on fire"
  end

  def write(slice : Bytes) : Nil
  end
end

describe SMTP::Client do
  describe "session start" do
    it "reads the greeting and parses EHLO capabilities" do
      smtp, server = smtp_client { }
      server.finish
      smtp.greeting.code.should eq(220)
      smtp.capabilities.should eq({
        "SIZE"                => ["35882577"],
        "8BITMIME"            => [] of String,
        "AUTH"                => ["PLAIN", "LOGIN", "XOAUTH2"],
        "ENHANCEDSTATUSCODES" => [] of String,
        "SMTPUTF8"            => [] of String,
      })
      smtp.max_size.should eq(35882577)
      smtp.auth_mechanisms.should eq(["PLAIN", "LOGIN", "XOAUTH2"])
      smtp.eight_bit_mime?.should be_true
      smtp.smtputf8?.should be_true
      smtp.enhanced_status_codes?.should be_true
      smtp.starttls?.should be_false
      smtp.capability?("8bitmime").should be_true
      smtp.tls?.should be_false
    end

    it "merges legacy AUTH= lines and keeps unknown keywords raw" do
      smtp, server = smtp_client(["AUTH LOGIN", "AUTH=LOGIN PLAIN", "SIZE 0", "STARTTLS", "X-FOO bar Baz", "pipelining"]) { }
      server.finish
      smtp.auth_mechanisms.should eq(["LOGIN", "PLAIN"])
      smtp.max_size.should be_nil
      smtp.starttls?.should be_true
      smtp.capabilities["X-FOO"].should eq(["bar", "Baz"])
      smtp.capability?("PIPELINING").should be_true
    end

    it "falls back to HELO when EHLO is rejected" do
      server = fake_server do |fake|
        fake.send "220 old.example.com"
        fake.expect "EHLO client.example.com"
        fake.send "502 5.5.1 Command not implemented"
        fake.expect "HELO client.example.com"
        fake.send "250 old.example.com"
      end
      smtp = SMTP::Client.new(server.connection, helo_domain: "client.example.com")
      server.finish
      smtp.capabilities.should be_empty
      smtp.max_size.should be_nil
      smtp.auth_mechanisms.should be_empty
    end

    it "raises ResponseError when HELO is rejected too" do
      server = fake_server do |fake|
        fake.send "220 old.example.com"
        fake.expect "EHLO localhost"
        fake.send "500 no"
        fake.expect "HELO localhost"
        fake.send "501 no either"
      end
      expect_raises(SMTP::ResponseError, /501/) { SMTP::Client.new(server.connection) }
      server.finish
    end

    it "raises ResponseError on a transient EHLO failure without HELO" do
      server = fake_server do |fake|
        fake.send "220 mail.example.com"
        fake.expect "EHLO localhost"
        fake.send "421 4.3.2 Shutting down"
      end
      error = expect_raises(SMTP::ResponseError) { SMTP::Client.new(server.connection) }
      error.code.should eq(421)
      server.finish
    end

    it "requires a 220 greeting" do
      server = fake_server(&.send("554 5.3.2 No service"))
      error = expect_raises(SMTP::ResponseError) { SMTP::Client.new(server.connection) }
      error.response.enhanced_code.should eq("5.3.2")
      server.finish
    end

    it "rejects an invalid helo_domain" do
      server = FakeServer.new
      expect_raises(ArgumentError) { SMTP::Client.new(server.connection, helo_domain: "a\r\nRSET") }
      expect_raises(ArgumentError) { SMTP::Client.new(server.connection, helo_domain: "") }
    end
  end

  describe "STARTTLS" do
    it "never falls back to plain text when STARTTLS is not advertised" do
      server = fake_server do |fake|
        smtp_handshake(fake, ["8BITMIME"])
        expect_raises(Exception, /closed the connection/) { fake.read_line }
      end
      expect_raises(ConnectionError, /does not support STARTTLS/) do
        SMTP::Client.new(server.connection, tls: Transport::TLS::StartTLS)
      end
      server.finish
      server.connection.closed?.should be_true
    end

    it "raises ResponseError when the server refuses STARTTLS" do
      server = fake_server do |fake|
        smtp_handshake(fake, ["STARTTLS"])
        fake.expect "STARTTLS"
        fake.send "454 4.7.0 TLS not available"
      end
      expect_raises(SMTP::ResponseError, /454/) do
        SMTP::Client.new(server.connection, tls: Transport::TLS::StartTLS)
      end
      server.finish
    end

    it "starts the TLS handshake after 220" do
      server = fake_server do |fake|
        smtp_handshake(fake, ["STARTTLS"])
        fake.expect "STARTTLS"
        fake.send "220 2.0.0 Ready to start TLS"
        fake.close
      end
      expect_raises(ConnectionError) do
        SMTP::Client.new(server.connection, tls: Transport::TLS::StartTLS)
      end
      server.finish
    end
  end

  describe "#authenticate" do
    it "sends AUTH PLAIN with an initial response" do
      smtp, server = smtp_client do |fake|
        fake.expect "AUTH PLAIN #{Base64.strict_encode("\0john@example.com\0secret")}"
        fake.send "235 2.7.0 Authentication successful"
      end
      smtp.authenticate(SASL::Plain.new("john@example.com", "secret")).code.should eq(235)
      server.finish
    end

    it "runs the AUTH LOGIN challenge loop" do
      smtp, server = smtp_client do |fake|
        fake.expect "AUTH LOGIN"
        fake.send "334 VXNlcm5hbWU6"
        fake.expect Base64.strict_encode("john@example.com")
        fake.send "334 UGFzc3dvcmQ6"
        fake.expect Base64.strict_encode("secret")
        fake.send "235 2.7.0 Accepted"
      end
      smtp.authenticate(SASL::Login.new("john@example.com", "secret"))
      server.finish
    end

    it "raises AuthenticationError after a failed XOAUTH2 exchange and stays usable" do
      smtp, server = smtp_client do |fake|
        fake.expect "AUTH XOAUTH2 #{Base64.strict_encode("user=john@example.com\u0001auth=Bearer tok\u0001\u0001")}"
        fake.send "334 #{Base64.strict_encode(%({"status":"401","schemes":"bearer"}))}"
        fake.expect ""
        fake.send "535 5.7.8 Username and Password not accepted"
        fake.expect "NOOP"
        fake.send "250 OK"
      end
      expect_raises(AuthenticationError, /535 5.7.8 Username and Password not accepted/) do
        smtp.authenticate(SASL::XOAuth2.new("john@example.com", "tok"))
      end
      smtp.noop
      server.finish
    end

    it "sends = for an empty initial response" do
      smtp, server = smtp_client do |fake|
        fake.expect "AUTH TEST ="
        fake.send "235 OK"
      end
      smtp.authenticate(EmptyInitial.new)
      server.finish
    end

    it "raises AuthenticationError on other failures" do
      smtp, server = smtp_client do |fake|
        fake.expect "AUTH LOGIN"
        fake.send "504 5.5.4 Unrecognized authentication type"
      end
      expect_raises(AuthenticationError, /504/) { smtp.authenticate(SASL::Login.new("john", "secret")) }
      server.finish
    end

    it "raises ProtocolError on an invalid Base64 challenge" do
      smtp, server = smtp_client do |fake|
        fake.expect "AUTH LOGIN"
        fake.send "334 !!!"
      end
      expect_raises(ProtocolError, /Base64/) { smtp.authenticate(SASL::Login.new("john", "secret")) }
      server.finish
      smtp.closed?.should be_true
    end

    it "redacts credentials in the log" do
      smtp, server = smtp_client do |fake|
        fake.expect "AUTH LOGIN"
        fake.send "334 VXNlcm5hbWU6"
        fake.read_line
        fake.send "334 UGFzc3dvcmQ6"
        fake.read_line
        fake.send "235 OK"
      end
      Log.capture("radbas.mail", level: :debug) do |logs|
        smtp.authenticate(SASL::Login.new("john@example.com", "secret"))
        logs.check(:debug, "C: AUTH LOGIN")
        logs.next(:debug, "S: 334 VXNlcm5hbWU6")
        logs.next(:debug, "C: <redacted>")
        logs.next(:debug, "S: 334 UGFzc3dvcmQ6")
        logs.next(:debug, "C: <redacted>")
      end
      server.finish
    end
  end

  describe "#send" do
    it "sends SIZE and BODY=8BITMIME and returns the final reply" do
      data = "Subject: Grüße\r\n\r\nHi\r\n"
      smtp, server = smtp_client do |fake|
        fake.expect "MAIL FROM:<john@example.com> SIZE=#{data.bytesize} BODY=8BITMIME"
        fake.send "250 2.1.0 OK"
        fake.expect "RCPT TO:<jane@example.com>"
        fake.send "250 2.1.5 OK"
        fake.expect "RCPT TO:<joe@example.com>"
        fake.send "251 2.1.5 User not local; will forward"
        fake.expect "DATA"
        fake.send "354 Go ahead"
        fake.expect "Subject: Grüße"
        fake.expect ""
        fake.expect "Hi"
        fake.expect "."
        fake.send "250 2.0.0 OK queued as 1234"
      end
      result = smtp.send(
        "john@example.com",
        ["jane@example.com", "joe@example.com"],
        data,
      )
      result.response.lines.should eq(["2.0.0 OK queued as 1234"])
      result.rejected.should be_empty
      server.finish
    end

    it "sends plain MAIL FROM for 7-bit data and without capabilities" do
      smtp, server = smtp_client([] of String) do |fake|
        fake.expect "MAIL FROM:<john@example.com>"
        fake.send "250 OK"
        fake.expect "RCPT TO:<jane@example.com>"
        fake.send "250 OK"
        fake.expect "DATA"
        fake.send "354 Go ahead"
        fake.expect "Hi"
        fake.expect "."
        fake.send "250 OK"
      end
      smtp.send(
        "john@example.com",
        ["jane@example.com"],
        "Hi".to_slice,
      )
      server.finish
    end

    it "does not send BODY=8BITMIME for 7-bit data" do
      smtp, server = smtp_client do |fake|
        fake.expect "MAIL FROM:<> SIZE=4"
        fake.send "250 OK"
        fake.expect "RCPT TO:<jane@example.com>"
        fake.send "250 OK"
        fake.expect "DATA"
        fake.send "354 Go ahead"
        fake.expect "Hi"
        fake.expect "."
        fake.send "250 OK"
      end
      smtp.send(
        "",
        ["jane@example.com"],
        "Hi\r\n",
      )
      server.finish
    end

    it "streams an IO with eight_bit: true and without SIZE" do
      smtp, server = smtp_client do |fake|
        fake.expect "MAIL FROM:<john@example.com> BODY=8BITMIME"
        fake.send "250 OK"
        fake.expect "RCPT TO:<jane@example.com>"
        fake.send "250 OK"
        fake.expect "DATA"
        fake.send "354 Go ahead"
        fake.expect "x" * 40_000
        fake.expect "."
        fake.send "250 OK"
      end
      io = IO::Memory.new("x" * 40_000)
      smtp.send(
        "john@example.com",
        Set{"jane@example.com"},
        io,
        eight_bit: true,
      )
      server.finish
    end

    it "sends SMTPUTF8 for non-ASCII addresses" do
      smtp, server = smtp_client do |fake|
        fake.expect "MAIL FROM:<john@example.com> SIZE=2 SMTPUTF8"
        fake.send "250 OK"
        fake.expect "RCPT TO:<jürgen@example.com>"
        fake.send "250 OK"
        fake.expect "DATA"
        fake.send "354 Go ahead"
        fake.expect "Hi"
        fake.expect "."
        fake.send "250 OK"
      end
      smtp.send(
        "john@example.com",
        ["jürgen@example.com"],
        "Hi",
      )
      server.finish
    end

    it "dot-stuffs and normalizes bare line endings" do
      smtp, server = smtp_client([] of String) do |fake|
        fake.expect "MAIL FROM:<john@example.com>"
        fake.send "250 OK"
        fake.expect "RCPT TO:<jane@example.com>"
        fake.send "250 OK"
        fake.expect "DATA"
        fake.send "354 Go ahead"
        fake.read_bytes(25).should eq("a\r\n..\r\n..b\r\nc\r\nd\r\ne.\r\n.\r\n")
        fake.send "250 OK"
      end
      smtp.send(
        "john@example.com",
        ["jane@example.com"],
        "a\n.\r\n.b\rc\nd\r\ne.",
      )
      server.finish
    end

    it "tries every recipient, then resets and raises RecipientsError when any is refused" do
      smtp, server = smtp_client([] of String) do |fake|
        fake.expect "MAIL FROM:<john@example.com>"
        fake.send "250 OK"
        fake.expect "RCPT TO:<jane@example.com>"
        fake.send "250 OK"
        fake.expect "RCPT TO:<nobody@example.com>"
        fake.send "550 5.1.1 User unknown"
        fake.expect "RCPT TO:<joe@example.com>"
        fake.send "450 4.2.1 Mailbox busy"
        fake.expect "RSET"
        fake.send "250 OK"
        fake.expect "NOOP"
        fake.send "250 OK"
      end
      error = expect_raises(SMTP::RecipientsError, /<nobody@example.com> 550 5.1.1 User unknown, <joe@example.com> 450/) do
        smtp.send(
          "john@example.com",
          ["jane@example.com", "nobody@example.com", "joe@example.com"],
          "Hi",
        )
      end
      error.rejected.keys.should eq(["nobody@example.com", "joe@example.com"])
      error.rejected["joe@example.com"].transient_failure?.should be_true
      error.response.enhanced_code.should eq("5.1.1")
      smtp.noop
      server.finish
    end

    it "delivers to the accepted recipients with partial: true" do
      smtp, server = smtp_client([] of String) do |fake|
        fake.expect "MAIL FROM:<john@example.com>"
        fake.send "250 OK"
        fake.expect "RCPT TO:<jane@example.com>"
        fake.send "250 OK"
        fake.expect "RCPT TO:<nobody@example.com>"
        fake.send "550 5.1.1 User unknown"
        fake.expect "DATA"
        fake.send "354 Go ahead"
        fake.expect "Hi"
        fake.expect "."
        fake.send "250 OK"
      end
      result = smtp.send(
        "john@example.com",
        ["jane@example.com", "nobody@example.com"],
        "Hi",
        partial: true,
      )
      result.response.code.should eq(250)
      result.rejected.keys.should eq(["nobody@example.com"])
      result.rejected["nobody@example.com"].code.should eq(550)
      server.finish
    end

    it "raises RecipientsError with partial: true when all recipients are refused" do
      smtp, server = smtp_client([] of String) do |fake|
        fake.expect "MAIL FROM:<john@example.com>"
        fake.send "250 OK"
        fake.expect "RCPT TO:<nobody@example.com>"
        fake.send "550 5.1.1 User unknown"
        fake.expect "RCPT TO:<nobody@example.com>"
        fake.send "550 5.1.1 User unknown"
        fake.expect "RSET"
        fake.send "250 OK"
      end
      error = expect_raises(SMTP::RecipientsError) do
        smtp.send(
          "john@example.com",
          ["nobody@example.com", "nobody@example.com"],
          "Hi",
          partial: true,
        )
      end
      error.rejected.keys.should eq(["nobody@example.com"])
      server.finish
    end

    it "stops at a 421 reply to RCPT" do
      smtp, server = smtp_client([] of String) do |fake|
        fake.expect "MAIL FROM:<john@example.com>"
        fake.send "250 OK"
        fake.expect "RCPT TO:<jane@example.com>"
        fake.send "421 4.3.2 Shutting down"
        fake.expect "RSET"
        fake.send "250 OK"
      end
      error = expect_raises(SMTP::ResponseError, /421/) do
        smtp.send(
          "john@example.com",
          ["jane@example.com", "joe@example.com"],
          "Hi",
          partial: true,
        )
      end
      error.should_not be_a(SMTP::RecipientsError)
      server.finish
    end

    it "raises ResponseError and resets on a 4xx reply to MAIL FROM" do
      smtp, server = smtp_client([] of String) do |fake|
        fake.expect "MAIL FROM:<john@example.com>"
        fake.send "451 4.3.0 Try again later"
        fake.expect "RSET"
        fake.send "250 OK"
      end
      error = expect_raises(SMTP::ResponseError) do
        smtp.send(
          "john@example.com",
          ["jane@example.com"],
          "Hi",
        )
      end
      error.response.transient_failure?.should be_true
      server.finish
    end

    it "raises ResponseError when the message is rejected after DATA" do
      smtp, server = smtp_client([] of String) do |fake|
        fake.expect "MAIL FROM:<john@example.com>"
        fake.send "250 OK"
        fake.expect "RCPT TO:<jane@example.com>"
        fake.send "250 OK"
        fake.expect "DATA"
        fake.send "354 Go ahead"
        fake.expect "Hi"
        fake.expect "."
        fake.send "554 5.7.1 Spam"
        fake.expect "RSET"
        fake.send "250 OK"
      end
      expect_raises(SMTP::ResponseError, /Spam/) do
        smtp.send(
          "john@example.com",
          ["jane@example.com"],
          "Hi",
        )
      end
      server.finish
    end

    it "closes the connection when reading the data fails" do
      smtp, server = smtp_client([] of String) do |fake|
        fake.expect "MAIL FROM:<john@example.com>"
        fake.send "250 OK"
        fake.expect "RCPT TO:<jane@example.com>"
        fake.send "250 OK"
        fake.expect "DATA"
        fake.send "354 Go ahead"
      end
      expect_raises(Exception, "disk on fire") do
        smtp.send(
          "john@example.com",
          ["jane@example.com"],
          FailingIO.new,
        )
      end
      server.finish
      smtp.closed?.should be_true
    end

    it "rejects addresses that could inject commands" do
      smtp, server = smtp_client do |fake|
        expect_raises(Exception, /closed the connection/) { fake.read_line }
      end
      expect_raises(ArgumentError) do
        smtp.send(
          "john@example.com>\r\nRSET",
          ["jane@example.com"],
          "Hi",
        )
      end
      expect_raises(ArgumentError) do
        smtp.send(
          "john@example.com",
          ["jane@example.com\n"],
          "Hi",
        )
      end
      expect_raises(ArgumentError) do
        smtp.send(
          "john@example.com",
          ["<jane@example.com>"],
          "Hi",
        )
      end
      expect_raises(ArgumentError) do
        smtp.send(
          "john@example.com",
          [""],
          "Hi",
        )
      end
      expect_raises(ArgumentError) do
        smtp.send(
          "john@example.com",
          [] of String,
          "Hi",
        )
      end
      smtp.close
      server.finish
    end
  end

  describe "other commands" do
    it "sends RSET, NOOP and QUIT" do
      smtp, server = smtp_client do |fake|
        fake.expect "RSET"
        fake.send "250 2.0.0 OK"
        fake.expect "NOOP"
        fake.send "250 2.0.0 OK"
        fake.expect "QUIT"
        fake.send "221 2.0.0 Bye"
      end
      smtp.rset.code.should eq(250)
      smtp.noop.code.should eq(250)
      smtp.quit.code.should eq(221)
      smtp.closed?.should be_true
      server.finish
    end

    it "closes the connection even if QUIT fails" do
      smtp, server = smtp_client do |fake|
        fake.expect "QUIT"
        fake.send "500 what"
      end
      expect_raises(SMTP::ResponseError) { smtp.quit }
      smtp.closed?.should be_true
      server.finish
    end

    it "sends raw commands" do
      smtp, server = smtp_client do |fake|
        fake.expect "VRFY <john@example.com>"
        fake.send "252 2.1.5 Cannot verify"
        fake.expect "EXPN staff"
        fake.send "502 5.5.1 Not implemented"
      end
      smtp.command("VRFY <john@example.com>").code.should eq(252)
      expect_raises(SMTP::ResponseError, /502/) { smtp.command("EXPN staff") }
      expect_raises(ArgumentError) { smtp.command("NOOP\r\nQUIT") }
      server.finish
    end
  end

  describe "errors" do
    it "raises ProtocolError on a garbage reply and closes the connection" do
      smtp, server = smtp_client do |fake|
        fake.expect "NOOP"
        fake.send "hello there"
      end
      expect_raises(ProtocolError, /Malformed/) { smtp.noop }
      smtp.closed?.should be_true
      server.finish
    end

    it "raises ConnectionError on EOF" do
      smtp, server = smtp_client do |fake|
        fake.expect "NOOP"
        fake.close
      end
      expect_raises(ConnectionError, /EOF/) { smtp.noop }
      smtp.closed?.should be_true
      server.finish
      expect_raises(ConnectionError, /closed/) { smtp.rset }
    end
  end

  describe ".open" do
    it "ends the session with QUIT after the block" do
      script = TCPScript.new do |socket|
        tcp_send socket, "220 mail.example.com"
        tcp_expect socket, "EHLO client.example.com"
        tcp_send socket, "250 mail.example.com"
        tcp_expect socket, "NOOP"
        tcp_send socket, "250 OK"
        tcp_expect socket, "QUIT"
        tcp_send socket, "221 Bye"
        socket.gets.should be_nil
      end
      result = SMTP::Client.open(
        "127.0.0.1",
        script.port,
        tls: Transport::TLS::None,
        helo_domain: "client.example.com",
      ) do |smtp|
        smtp.noop
        smtp
      end
      script.finish
      result.closed?.should be_true
    end

    it "sends QUIT when the block raises" do
      script = TCPScript.new do |socket|
        tcp_send socket, "220 mail.example.com"
        tcp_expect socket, "EHLO localhost"
        tcp_send socket, "250 mail.example.com"
        tcp_expect socket, "RSET"
        tcp_send socket, "451 busy"
        tcp_expect socket, "QUIT"
        tcp_send socket, "221 Bye"
      end
      expect_raises(SMTP::ResponseError, /451/) do
        SMTP::Client.open(
          "127.0.0.1",
          script.port,
          tls: Transport::TLS::None,
          &.rset
        )
      end
      script.finish
    end

    it "skips QUIT after a ConnectionError" do
      script = TCPScript.new do |socket|
        tcp_send socket, "220 mail.example.com"
        tcp_expect socket, "EHLO localhost"
        tcp_send socket, "250 mail.example.com"
        tcp_expect socket, "NOOP"
      end
      expect_raises(ConnectionError) do
        SMTP::Client.open(
          "127.0.0.1",
          script.port,
          tls: Transport::TLS::None,
          &.noop
        )
      end
      script.finish
    end

    it "returns an open client without a block" do
      script = TCPScript.new do |socket|
        tcp_send socket, "220 mail.example.com"
        tcp_expect socket, "EHLO localhost"
        tcp_send socket, "250-mail.example.com"
        tcp_send socket, "250 SIZE 1000"
        tcp_expect socket, "QUIT"
        tcp_send socket, "221 Bye"
      end
      smtp = SMTP::Client.open(
        "127.0.0.1",
        script.port,
        tls: Transport::TLS::None,
      )
      smtp.max_size.should eq(1000)
      smtp.quit
      script.finish
    end

    it "refuses to continue without STARTTLS by default" do
      script = TCPScript.new do |socket|
        tcp_send socket, "220 mail.example.com"
        tcp_expect socket, "EHLO localhost"
        tcp_send socket, "250 mail.example.com"
        socket.gets.should be_nil
      end
      expect_raises(ConnectionError, /STARTTLS/) { SMTP::Client.open("127.0.0.1", script.port) { } }
      script.finish
    end
  end
end
