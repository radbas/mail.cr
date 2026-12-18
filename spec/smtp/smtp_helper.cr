require "../support/foundation_helper"
require "../../src/radbas-mail/smtp/**"

include Radbas::Mail

EHLO_REPLY = [
  "250-mail.example.com Hello",
  "250-SIZE 35882577",
  "250-8BITMIME",
  "250-AUTH PLAIN LOGIN XOAUTH2",
  "250-ENHANCEDSTATUSCODES",
  "250 SMTPUTF8",
]

# Sends the greeting, expects EHLO and answers with `caps` as EHLO keywords.
def smtp_handshake(fake : FakeServer, caps : Array(String) = EHLO_REPLY[1..].map(&.byte_slice(4))) : Nil
  fake.send "220 mail.example.com ESMTP ready"
  fake.expect "EHLO localhost"
  lines = ["mail.example.com Hello"] + caps
  lines.each_with_index do |line, i|
    fake.send "250#{i == lines.size - 1 ? ' ' : '-'}#{line}"
  end
end

# Like `FakeServer.new.script`, but closes the server socket when the script fails, so a
# client waiting for a reply gets EOF instead of hanging.
def fake_server(&script : FakeServer ->) : FakeServer
  FakeServer.new.script do |fake|
    script.call(fake)
  rescue ex
    fake.close
    raise ex
  end
end

# Runs `script` on a fake server and returns a client connected to it after the handshake.
def smtp_client(caps : Array(String)? = nil, &script : FakeServer ->) : {SMTP::Client, FakeServer}
  server = fake_server do |fake|
    caps ? smtp_handshake(fake, caps) : smtp_handshake(fake)
    script.call(fake)
  end
  {SMTP::Client.new(server.connection), server}
end

# Accepts one TCP connection on 127.0.0.1 and runs a script on it, for `Client.open`.
class TCPScript
  getter port : Int32

  @done = Channel(Exception?).new(1)

  def initialize(&script : TCPSocket ->)
    server = TCPServer.new("127.0.0.1", 0)
    @port = server.local_address.port
    spawn do
      socket = server.accept
      socket.read_timeout = 5.seconds
      begin
        script.call(socket)
      ensure
        socket.close
      end
      @done.send(nil)
    rescue ex
      @done.send(ex)
    ensure
      server.close
    end
  end

  def finish : Nil
    select
    when ex = @done.receive
      raise ex if ex
    when timeout(5.seconds)
      raise "TCP script did not finish"
    end
  end
end

def tcp_send(socket : IO, line : String) : Nil
  socket << line << "\r\n"
  socket.flush
end

def tcp_expect(socket : IO, line : String) : Nil
  socket.gets("\r\n", chomp: true).should eq(line)
end
