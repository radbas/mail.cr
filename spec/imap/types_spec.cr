require "./imap_helper"

# Parses a parenthesized value, for example a BODYSTRUCTURE.
private def value(text : String) : IMAP::Value
  parse_response("* X #{text}\r\n").as(IMAP::Untagged).data[0]
end

private def body(text : String) : IMAP::BodyStructure
  IMAP::BodyStructure.from(value(text))
end

GMAIL = <<-BODY.gsub("\n", "")
  ((("TEXT" "PLAIN" ("CHARSET" "UTF-8") NIL NIL "QUOTED-PRINTABLE" 1234 30 NIL NIL NIL)
  ("TEXT" "HTML" ("CHARSET" "UTF-8") NIL NIL "QUOTED-PRINTABLE" 5678 100 NIL NIL NIL)
   "ALTERNATIVE" ("BOUNDARY" "000000000000abc") NIL NIL)
  ("APPLICATION" "PDF" ("NAME" "invoice.pdf") "<f_abc123>" NIL "BASE64" 40000 NIL
   ("ATTACHMENT" ("FILENAME" "invoice.pdf")) NIL NIL) "MIXED" ("BOUNDARY" "000000000000def") NIL NIL)
  BODY

DOVECOT = <<-BODY.gsub("\n", "")
  (("text" "plain" ("charset" "us-ascii") NIL NIL "7bit" 25 1 NIL NIL NIL NIL)
  ("message" "rfc822" ("name" "fwd.eml") NIL NIL "7bit" 600
   ("Mon, 7 Dec 2026 10:00:00 +0000" "Hello" (("John Doe" NIL "john" "example.com"))
    (("John Doe" NIL "john" "example.com")) (("John Doe" NIL "john" "example.com"))
    ((NIL NIL "jane" "example.org")) NIL NIL NIL "<abc@example.com>")
   (("text" "plain" ("charset" "utf-8") NIL NIL "8bit" 10 1 NIL NIL NIL NIL)
    ("image" "png" ("name" "a.png") "<img1>" NIL "base64" 300 NIL ("inline" ("filename" "a.png")) NIL NIL)
    "related" ("boundary" "inner") NIL NIL NIL)
   20 NIL ("attachment" ("filename" "fwd.eml")) NIL NIL)
  "mixed" ("boundary" "outer") NIL NIL NIL)
  BODY

EXCHANGE = <<-BODY.gsub("\n", "")
  (("text" "plain" ("charset" "utf-8") NIL NIL "quoted-printable" 300 12 NIL NIL "en-US" NIL)
  ("application" "vnd.openxmlformats-officedocument.spreadsheetml.sheet" ("name" "report.xlsx") NIL
   "report.xlsx" "base64" 12000 NIL
   ("attachment" ("filename" "report.xlsx" "size" "8800" "creation-date" "Tue, 08 Dec 2026 09:00:00 GMT"))
   NIL NIL)
  ("message" "rfc822" NIL NIL NIL "7bit" 1024 NIL ("attachment" NIL) NIL NIL)
  "mixed" ("boundary" "_002_") NIL "en-US")
  BODY

describe IMAP::BodyStructure do
  it "parses a Gmail structure" do
    root = body(GMAIL)
    root.multipart?.should be_true
    root.mime_type.should eq("multipart/mixed")
    root.params["boundary"].should eq("000000000000def")
    root.section.should eq("")
    alternative = root.children[0]
    alternative.subtype.should eq("alternative")
    alternative.section.should eq("1")
    alternative.children.map(&.section).should eq(["1.1", "1.2"])
    text = root.text_part.should_not(be_nil)
    text.section.should eq("1.1")
    text.params["charset"].should eq("UTF-8")
    text.encoding.should eq("quoted-printable")
    text.size.should eq(1234)
    text.lines.should eq(30)
    root.html_part.should_not(be_nil).section.should eq("1.2")
    pdf = root.attachments.first
    pdf.section.should eq("2")
    pdf.mime_type.should eq("application/pdf")
    pdf.id.should eq("<f_abc123>")
    pdf.disposition.should eq("attachment")
    pdf.filename.should eq("invoice.pdf")
    root.attachments.size.should eq(1)
  end

  it "parses a Dovecot structure with an embedded message" do
    root = body(DOVECOT)
    root.text_part.should_not(be_nil).section.should eq("1")
    message = root.children[1]
    message.message?.should be_true
    message.section.should eq("2")
    message.lines.should eq(20)
    message.envelope.should_not(be_nil).subject.should eq("Hello")
    message.envelope.should_not(be_nil).to.map(&.email).should eq(["jane@example.org"])
    inner = message.body.should_not(be_nil)
    inner.subtype.should eq("related")
    inner.section.should eq("2")
    inner.children.map(&.section).should eq(["2.1", "2.2"])
    root.find("2.2").should_not(be_nil).mime_type.should eq("image/png")
    root.find("2").should be(message)
    root.find("9").should be_nil
    root.attachments.should eq([message])
  end

  it "parses an Exchange structure with quirks" do
    root = body(EXCHANGE)
    root.language.should eq(["en-US"])
    text = root.children[0]
    text.language.should eq(["en-US"])
    sheet = root.children[1]
    sheet.description.should eq("report.xlsx")
    sheet.disposition_params["size"].should eq("8800")
    sheet.attachment?.should be_true
    message = root.children[2]
    message.message?.should be_true
    message.envelope.should be_nil
    message.disposition.should eq("attachment")
    root.attachments.size.should eq(2)
  end

  it "numbers a single-part message as section 1" do
    root = body(%(("TEXT" "PLAIN" ("CHARSET" "US-ASCII") NIL NIL "7BIT" 3028 92)))
    root.section.should eq("1")
    root.lines.should eq(92)
    root.md5.should be_nil
    root.text_part.should be(root)
  end

  it "accepts structures without extension data (BODY)" do
    root = body(%((("text" "plain" ("charset" "us-ascii") NIL NIL "7bit" 10 1)("text" "html" NIL NIL NIL "7bit" 20 1) "alternative")))
    root.subtype.should eq("alternative")
    root.params.should be_empty
    root.children[1].params.should be_empty
    root.html_part.should_not(be_nil).section.should eq("2")
  end

  it "is lenient about NIL, empty and odd values" do
    root = body(<<-BODY.gsub("\n", ""))
      (("text" "plain" () NIL NIL "7bit" 10)(NIL NIL ("name" NIL) NIL NIL NIL NIL NIL "INLINE" NIL NIL)
      ("image" "jpeg" ("name" "photo.jpg") NIL NIL "base64" 99 NIL ("attachment" NIL) ("en" "de") "http://x"))
      BODY
    root.subtype.should eq("mixed")
    root.children[0].lines.should be_nil
    odd = root.children[1]
    odd.mime_type.should eq("application/octet-stream")
    odd.params["name"].should eq("")
    odd.disposition.should eq("inline")
    photo = root.children[2]
    photo.disposition.should eq("attachment")
    photo.filename.should eq("photo.jpg")
    photo.language.should eq(["en", "de"])
    photo.location.should eq("http://x")
  end

  it "treats a named part without disposition as an attachment" do
    root = body(%((("text" "plain" NIL NIL NIL "7bit" 1 1)("application" "zip" ("name" "a.zip") NIL NIL "base64" 9) "mixed")))
    root.attachments.map(&.section).should eq(["2"])
  end
end

describe IMAP::Envelope do
  it "parses an envelope with NIL fields" do
    envelope = IMAP::Envelope.from(value(<<-ENVELOPE.gsub("\n", "")))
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
    envelope = IMAP::Envelope.from(value(<<-ENVELOPE.gsub("\n", "")))
      (NIL NIL NIL NIL NIL ((NIL NIL "friends" NIL)("John Doe" NIL "john" "example.com")(NIL NIL NIL NIL)
      ("Jane" NIL "jane" "example.org")) ((NIL NIL "undisclosed-recipients" NIL)(NIL NIL NIL NIL)) NIL NIL NIL)
      ENVELOPE
    envelope.subject.should be_nil
    envelope.to.map(&.email).should eq(["john@example.com", "jane@example.org"])
    envelope.to.map(&.group).should eq(["friends", nil])
    envelope.cc.should be_empty
  end

  it "accepts a truncated envelope" do
    envelope = IMAP::Envelope.from(value(%(("date" "subject"))))
    envelope.subject.should eq("subject")
    envelope.message_id.should be_nil
  end
end

describe IMAP::FetchResult do
  it "decodes FETCH items" do
    response = parse_response("* 12 FETCH (UID 4827 FLAGS (\\Seen $Junk) INTERNALDATE \" 7-Jul-1996 02:44:25 -0700\" " \
                              "RFC822.SIZE 4286 MODSEQ (12121231000) ENVELOPE (NIL \"Hi\" NIL NIL NIL NIL NIL NIL NIL NIL) " \
                              "BODY[HEADER.FIELDS (SUBJECT)] {13}\r\nSubject: Hi\r\n BODY[1] \"text\" BODY[]<0> {3}\r\nabc " \
                              "BINARY[2] NIL BODYSTRUCTURE (\"text\" \"plain\" NIL NIL NIL \"7bit\" 4 1))\r\n")
    result = IMAP::FetchResult.from(response.as(IMAP::Untagged))
    result.seq.should eq(12)
    result.uid.should eq(4827)
    result.flags.should eq(["\\Seen", "$Junk"])
    result.internal_date.should eq(Time.utc(1996, 7, 7, 9, 44, 25))
    result.size.should eq(4286)
    result.modseq.should eq(12121231000)
    result.envelope.should_not(be_nil).subject.should eq("Hi")
    result.body_structure.should_not(be_nil).mime_type.should eq("text/plain")
    String.new(result.sections["BODY[HEADER.FIELDS (SUBJECT)]"]).should eq("Subject: Hi\r\n")
    String.new(result.section("1").should_not(be_nil)).should eq("text")
    String.new(result.sections["BODY[]<0>"]).should eq("abc")
    result.section("2").should be_nil
    result.items["BINARY[2]"]?.should be_nil
  end
end

describe IMAP::Mailbox do
  it "parses LIST responses with SPECIAL-USE" do
    response = parse_response(%(* LIST (\\HasNoChildren \\Sent) "/" "Gesendete Objekte"\r\n)).as(IMAP::Untagged)
    mailbox = IMAP::Mailbox.from(response)
    mailbox.name.should eq("Gesendete Objekte")
    mailbox.delimiter.should eq("/")
    mailbox.special_use.should eq(IMAP::SpecialUse::Sent)
    mailbox.selectable?.should be_true
    mailbox.inbox?.should be_false

    response = parse_response(%(* LIST (\\Noselect \\HasChildren) "." "Entw&APw-rfe"\r\n)).as(IMAP::Untagged)
    mailbox = IMAP::Mailbox.from(response)
    mailbox.name.should eq("Entwürfe")
    mailbox.special_use.should be_nil
    mailbox.selectable?.should be_false
    mailbox.attribute?("\\haschildren").should be_true
    IMAP::Mailbox.from(response, utf8: true).name.should eq("Entw&APw-rfe")

    ["\\All", "\\Archive", "\\Drafts", "\\Flagged", "\\Junk", "\\Trash"].each do |attribute|
      response = parse_response(%(* LIST (#{attribute}) "/" x\r\n)).as(IMAP::Untagged)
      IMAP::Mailbox.from(response).special_use.to_s.should eq(attribute[1..])
    end
  end
end

describe IMAP::MailboxStatus do
  it "builds the status of SELECT" do
    untagged = [
      "* 172 EXISTS", "* 1 RECENT", "* OK [UNSEEN 12] Message 12 is first unseen",
      "* OK [UIDVALIDITY 3857529045] UIDs valid", "* OK [UIDNEXT 4392] Predicted next UID",
      "* FLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft)",
      "* OK [PERMANENTFLAGS (\\Deleted \\Seen \\*)] Limited", "* OK [HIGHESTMODSEQ 715194045007] Highest",
    ].map { |line| parse_response(line + "\r\n").as(IMAP::Untagged) }
    tagged = parse_response("a1 OK [READ-ONLY] EXAMINE completed\r\n").as(IMAP::Tagged)
    status = IMAP::MailboxStatus.from_select("INBOX", untagged, tagged)
    status.exists.should eq(172)
    status.recent.should eq(1)
    status.first_unseen.should eq(12)
    status.uid_validity.should eq(3857529045)
    status.uid_next.should eq(4392)
    status.flags.size.should eq(5)
    status.permanent_flags.should eq(["\\Deleted", "\\Seen", "\\*"])
    status.highest_modseq.should eq(715194045007)
    status.read_only?.should be_true
    status.no_modseq?.should be_false
  end

  it "builds the status of STATUS" do
    response = parse_response("* STATUS INBOX (MESSAGES 231 UIDNEXT 44292 UNSEEN 3 UIDVALIDITY 9 HIGHESTMODSEQ 77 SIZE 1000)\r\n")
    status = IMAP::MailboxStatus.from_status("INBOX", response.as(IMAP::Untagged))
    {status.exists, status.uid_next, status.unseen, status.uid_validity, status.highest_modseq, status.size}
      .should eq({231, 44292, 3, 9, 77, 1000})
  end
end

describe IMAP::Event do
  it "turns responses into events" do
    event = ->(line : String) { IMAP::Event.from(parse_response(line + "\r\n")) }
    event.call("* 5 EXISTS").as(IMAP::Event::Exists).count.should eq(5)
    event.call("* 3 EXPUNGE").as(IMAP::Event::Expunge).seq.should eq(3)
    vanished = event.call("* VANISHED (EARLIER) 41,43:45").as(IMAP::Event::Vanished)
    vanished.earlier?.should be_true
    vanished.uids.to_a.should eq([41, 43, 44, 45])
    event.call("* VANISHED 7").as(IMAP::Event::Vanished).earlier?.should be_false
    flags = event.call("* 4 FETCH (UID 9 FLAGS (\\Seen) MODSEQ (77))").as(IMAP::Event::FlagsChanged)
    {flags.seq, flags.uid, flags.flags, flags.modseq}.should eq({4, 9, ["\\Seen"], 77})
    event.call("* 4 FETCH (UID 9)").should be_nil
    event.call("* OK [ALERT] Maintenance").as(IMAP::Event::Alert).text.should eq("Maintenance")
    event.call("a1 NO [ALERT] Password expired").as(IMAP::Event::Alert).text.should eq("Password expired")
    event.call("* BYE Shutting down").as(IMAP::Event::Bye).text.should eq("Shutting down")
    event.call("* OK Still here").should be_nil
    event.call("* FLAGS (\\Seen)").should be_nil
  end
end

describe "UIDPLUS data" do
  it "parses COPYUID and APPENDUID" do
    code = parse_response("a1 OK [COPYUID 38505 304,319:320 3956:3958] Done\r\n").as(IMAP::Tagged).code
    IMAP::CopyUID.from(code).should eq(IMAP::CopyUID.new(38505, [304_u32, 319_u32, 320_u32], [3956_u32, 3957_u32, 3958_u32]))
    code = parse_response("a1 OK [APPENDUID 38505 3955] Done\r\n").as(IMAP::Tagged).code
    IMAP::AppendUID.from(code).should eq(IMAP::AppendUID.new(38505, 3955))
    IMAP::AppendUID.from(nil).should be_nil
    IMAP::CopyUID.from(IMAP::ResponseCode.new("COPYUID", ["x"] of IMAP::Value)).should be_nil
  end
end

describe IMAP::Namespaces do
  it "parses NAMESPACE" do
    response = parse_response(%(* NAMESPACE (("" "/")("#mh/" "/")) NIL (("#shared/" "/"))\r\n)).as(IMAP::Untagged)
    namespaces = IMAP::Namespaces.from(response)
    namespaces.personal.should eq([IMAP::Namespace.new("", "/"), IMAP::Namespace.new("#mh/", "/")])
    namespaces.other.should be_empty
    namespaces.shared.first.prefix.should eq("#shared/")
  end
end
