require "./imap_helper"

describe IMAP::Envelope do
  it "parses an envelope with NIL fields" do
    envelope = IMAP::Envelope.from(parse_value(<<-ENVELOPE.gsub("\n", "")))
      ("Tue, 8 Dec 2026 10:00:00 +0000" "=?UTF-8?Q?Gr=C3=BC=C3=9Fe?="
       (("John Doe" NIL "john" "example.com")) NIL NIL ((NIL NIL "jane" "example.org"))
       NIL NIL "<parent@example.com>" "<id@example.com>")
      ENVELOPE
    envelope.date.should eq("Tue, 8 Dec 2026 10:00:00 +0000")
    envelope.subject.should eq("=?UTF-8?Q?Gr=C3=BC=C3=9Fe?=")
    from = envelope.from.first
    from.name.should eq("John Doe")
    from.mailbox.should eq("john")
    from.host.should eq("example.com")
    from.email.should eq("john@example.com")
    envelope.sender.should be_empty
    envelope.to.first.name.should be_nil
    envelope.in_reply_to.should eq("<parent@example.com>")
    envelope.message_id.should eq("<id@example.com>")
  end

  it "flattens groups" do
    envelope = IMAP::Envelope.from(parse_value(<<-ENVELOPE.gsub("\n", "")))
      (NIL NIL NIL NIL NIL ((NIL NIL "friends" NIL)("John Doe" NIL "john" "example.com")(NIL NIL NIL NIL)
      ("Jane" NIL "jane" "example.org")) ((NIL NIL "undisclosed-recipients" NIL)(NIL NIL NIL NIL)) NIL NIL NIL)
      ENVELOPE
    envelope.subject.should be_nil
    envelope.to.map(&.email).should eq(["john@example.com", "jane@example.org"])
    envelope.to.map(&.group).should eq(["friends", nil])
    envelope.cc.should be_empty
  end

  it "accepts a truncated envelope" do
    envelope = IMAP::Envelope.from(parse_value(%(("date" "subject"))))
    envelope.subject.should eq("subject")
    envelope.message_id.should be_nil
  end
end
