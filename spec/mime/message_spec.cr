require "./mime_helper"

include Radbas::Mail

private MAIL = <<-EOM
  From: =?UTF-8?Q?J=C3=B6hn?= Doe <john@example.com>
  Sender: Assistant <assistant@example.com>
  To: Jane <jane@example.com>, bob@example.com
  Cc: JANE@example.com, carol@example.com
  Bcc: dave@example.com
  Reply-To: replies@example.com
  Subject: =?UTF-8?B?R3LDvMOfZQ==?= from John
  Date: Tue, 1 Jul 2003 10:52:37 +0200
  Message-ID: <abc@example.com>
  In-Reply-To: <parent@example.com>
  References: <root@example.com>
   <parent@example.com>
  Content-Type: text/plain

  Body
  EOM

describe MIME::Message do
  message = MIME::Message.parse(MAIL)

  it "decodes the typed accessors" do
    message.subject.should eq("Grüße from John")
    message.from.should eq([MIME::Address.new("Jöhn Doe", "john@example.com")])
    message.sender.first.email.should eq("assistant@example.com")
    message.to.map(&.email).should eq(["jane@example.com", "bob@example.com"])
    message.cc.size.should eq(2)
    message.bcc.map(&.email).should eq(["dave@example.com"])
    message.reply_to.map(&.email).should eq(["replies@example.com"])
    message.date.should eq(Time.utc(2003, 7, 1, 8, 52, 37))
    message.message_id.should eq("abc@example.com")
    message.in_reply_to.should eq("parent@example.com")
    message.references.should eq(["root@example.com", "parent@example.com"])
  end

  it "computes the envelope" do
    message.envelope_from.should eq("assistant@example.com")
    message.envelope_recipients.should eq(["jane@example.com", "bob@example.com", "carol@example.com", "dave@example.com"])
    MIME::Message.parse("From: john@example.com\n\n").envelope_from.should eq("john@example.com")
    MIME::Message.parse("\n").envelope_from.should be_nil
  end

  it "never writes Bcc and uses CRLF" do
    output = message.to_s
    output.should_not contain("dave@example.com")
    output.should_not match(/(?<!\r)\n/)
    message.headers["Bcc"].should eq("dave@example.com")
  end

  it "returns nil for missing headers" do
    empty = MIME::Message.parse("")
    empty.subject.should be_nil
    empty.date.should be_nil
    empty.message_id.should be_nil
    empty.references.should be_empty
    empty.from.should be_empty
  end

  describe ".parse_date" do
    it "parses RFC 5322 and obsolete forms" do
      utc = Time.utc(2003, 7, 1, 10, 52, 0)
      {
        "Tue, 1 Jul 2003 10:52:00 +0000"         => utc,
        "1 Jul 2003 10:52 GMT"                   => utc,
        "Tue,  1 Jul 03 10:52:00 UT"             => utc,
        "Tue, 01 Jul 2003 06:52:00 EDT"          => utc,
        "Tue, 1 Jul 2003 03:52:00 PDT (comment)" => utc,
        "tue, 1 JULY 2003 10:52:00 Z"            => utc,
        "Tue Jul  1 10:52:00 2003"               => utc,
        "Tue, 1 Jul 2003 10:52:00"               => utc,
        "Tue, 1 Jul 2003 12:52:00 +0200 (CEST)"  => utc,
        "1 Jul 99 10:52:00 -0000"                => Time.utc(1999, 7, 1, 10, 52, 0),
      }.each do |input, expected|
        MIME::Message.parse_date(input).should eq(expected)
      end
    end

    it "returns nil for garbage" do
      ["", "yesterday", "32 Jul 2003 10:00", "1 Foo 2003", "1 Jul 2003 aa:bb"].each do |input|
        MIME::Message.parse_date(input).should be_nil
      end
    end

    it "adds a warning for an unparseable Date header" do
      broken = MIME::Message.parse("Date: someday\n\n")
      broken.date.should be_nil
      broken.warnings.should eq(["unparseable Date: someday"])
    end
  end

  it "parses ids without angle brackets" do
    MIME::Message.parse_ids("<a@x> junk <b@x>").should eq(["a@x", "b@x"])
    MIME::Message.parse_ids("a@x b@x").should eq(["a@x", "b@x"])
  end

  describe "body selection" do
    mail = <<-EOM
      Content-Type: multipart/mixed; boundary=m

      --m
      Content-Type: multipart/alternative; boundary=a

      --a
      Content-Type: text/plain

      plain
      --a
      Content-Type: multipart/related; boundary=r

      --r
      Content-Type: text/html

      <img src="cid:logo">
      --r
      Content-Type: image/png
      Content-ID: <logo>

      PNG
      --r--
      --a--
      --m
      Content-Type: text/plain
      Content-Disposition: attachment; filename=notes.txt

      notes
      --m
      Content-Type: application/pdf

      PDF
      --m--
      EOM
    nested = MIME::Message.parse(mail)

    it "finds the text and HTML bodies" do
      nested.text_body.try(&.text).should eq("plain")
      nested.html_body.try(&.text).should eq(%(<img src="cid:logo">))
    end

    it "lists attachments but not bodies or inline images" do
      nested.attachments.map(&.content_type).should eq(["text/plain", "application/pdf"])
      nested.attachments.first.filename.should eq("notes.txt")
    end

    it "resolves Content-IDs" do
      nested.find_by_content_id("cid:logo").try(&.text).should eq("PNG")
      nested.find_by_content_id("<logo>").should_not be_nil
      nested.find_by_content_id("nope").should be_nil
    end

    it "uses a single-part message as its own body" do
      single = MIME::Message.parse("Content-Type: text/html\n\n<p>hi</p>")
      single.html_body.should be(single)
      single.text_body.should be_nil
      single.attachments.should be_empty
    end
  end
end
