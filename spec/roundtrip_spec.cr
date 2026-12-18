require "./spec_helper"

include Radbas::Mail

# Glues the layers together the way an application does (DESIGN §3, §5):
# MIME builds the message, SMTP submits it, IMAP appends the same bytes to Sent.
describe "build → send → append → parse" do
  it "carries the same message through all layers" do
    msg = MIME::Builder.build do |b|
      b.from "John Doe <john@example.com>"
      b.to "Jane Roe <jane@example.com>"
      b.bcc "audit@example.com"
      b.subject "Grüße"
      b.text "Hello Jane,\n.leading dot\n"
      b.attach "data.bin", Bytes[0, 1, 2, 255], content_type: "application/octet-stream"
    end
    data = msg.to_s
    from = msg.envelope_from || raise "message has no sender"

    smtp_received = ""
    smtp_server = FakeServer.new.script do |fake|
      fake.send "220 mx.example.com ESMTP"
      fake.expect "EHLO client.example.com"
      fake.send "250-mx.example.com"
      fake.send "250 8BITMIME"
      fake.expect "MAIL FROM:<john@example.com>"
      fake.send "250 OK"
      fake.expect "RCPT TO:<jane@example.com>"
      fake.send "250 OK"
      fake.expect "RCPT TO:<audit@example.com>"
      fake.send "250 OK"
      fake.expect "DATA"
      fake.send "354 Go ahead"
      lines = [] of String
      while (line = fake.read_line) != "."
        lines << line
      end
      smtp_received = lines.join("\r\n") + "\r\n"
      fake.send "250 2.0.0 queued"
    end
    smtp = SMTP::Client.new(smtp_server.connection, helo_domain: "client.example.com")
    sent = smtp.send(
      from,
      msg.envelope_recipients,
      data,
    )
    sent.response.code.should eq(250)
    smtp_server.finish

    imap_received = ""
    imap_server = FakeServer.new.script do |fake|
      fake.send "* OK [CAPABILITY IMAP4rev1 UIDPLUS] ready"
      line = fake.expect(/^(\S+) APPEND Sent \(\\Seen\) \{(\d+)\}$/)
      tag, size = line.split(' ', 2)[0], line[/\{(\d+)\}$/, 1].to_i
      fake.send "+ go ahead"
      imap_received = fake.read_bytes(size)
      fake.expect ""
      fake.send "#{tag} OK [APPENDUID 1 42] done"
    end
    imap = IMAP::Client.new(imap_server.connection)
    uid = imap.append(
      "Sent",
      data,
      flags: [IMAP::Flags::SEEN],
    )
    uid.should_not be_nil
    imap_server.finish
    imap.close

    imap_received.should eq(data)
    smtp_received.should eq(data.gsub(/^\./m, ".."))

    parsed = MIME::Message.parse(imap_received)
    parsed.subject.should eq("Grüße")
    parsed.from.first.email.should eq("john@example.com")
    parsed.bcc.should be_empty
    parsed.text_body.should_not(be_nil).text.should eq("Hello Jane,\n.leading dot\n")
    parsed.attachments.first.decoded_body.should eq(Bytes[0, 1, 2, 255])
  end
end
