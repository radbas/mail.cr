require "./mime_helper"

include Radbas::Mail

private def crlf_only?(text : String) : Bool
  !text.matches?(/(?<!\r)\n|\r(?!\n)/)
end

describe MIME::Builder do
  it "builds a text-only message as a single part" do
    message = MIME::Builder.build do |b|
      b.from "John Doe <john@example.com>"
      b.to "jane@example.com"
      b.subject "Hello"
      b.text "Hi Jane,\nbye."
    end
    message.multipart?.should be_false
    message.content_type.should eq("text/plain")
    message.charset.should eq("utf-8")
    message.transfer_encoding.should eq("7bit")
    message.headers["MIME-Version"].should eq("1.0")
    message.headers["Message-ID"].should match(/\A<[0-9a-f]{32}@example\.com>\z/)
    message.date.should_not be_nil
    message.text.should eq("Hi Jane,\nbye.")
    output = message.to_s
    crlf_only?(output).should be_true
    output.should contain("\r\n\r\nHi Jane,\r\nbye.")
  end

  it "orders the standard headers" do
    message = MIME::Builder.build do |b|
      b.from "john@example.com"
      b.to "jane@example.com"
      b.subject "s"
      b.header "X-Custom", "v"
      b.text "t"
    end
    message.headers.map(&.[0]).should eq(%w[Date From To Subject Message-ID X-Custom MIME-Version Content-Type Content-Transfer-Encoding])
  end

  it "uses multipart/alternative for text and HTML" do
    message = MIME::Builder.build(&.text("plain").html("<p>html</p>"))
    message.content_type.should eq("multipart/alternative")
    message.parts.map(&.content_type).should eq(%w[text/plain text/html])
  end

  it "wraps HTML and inline parts in multipart/related" do
    message = MIME::Builder.build do |b|
      b.text "plain"
      b.html %(<img src="cid:logo@example.com">)
      b.inline "logo.png", Bytes[137, 80, 78, 71], content_id: "<logo@example.com>"
    end
    message.content_type.should eq("multipart/related")
    message.content_type_params["type"].should eq("multipart/alternative")
    message.parts.map(&.content_type).should eq(%w[multipart/alternative image/png])
    logo = message.find_by_content_id("logo@example.com").should_not(be_nil)
    logo.headers["Content-ID"].should eq("<logo@example.com>")
    logo.disposition.should eq("inline")
    logo.transfer_encoding.should eq("base64")
  end

  it "wraps everything in multipart/mixed for attachments" do
    message = MIME::Builder.build do |b|
      b.html "<p>html</p>"
      b.inline "logo.png", Bytes[1], content_id: "logo"
      b.attach "report.pdf", "%PDF", content_type: "application/pdf"
      b.attach "data.bin", IO::Memory.new(Bytes[0, 255])
    end
    message.content_type.should eq("multipart/mixed")
    message.parts.map(&.content_type).should eq(%w[multipart/related application/pdf application/octet-stream])
    message.attachments.map(&.filename).should eq(["report.pdf", "data.bin"])
  end

  it "builds attachments without any body" do
    message = MIME::Builder.build(&.attach("a.txt", "x"))
    message.content_type.should eq("multipart/mixed")
    message.parts.size.should eq(1)
  end

  it "sends inline parts without HTML as attachments of a mixed message" do
    message = MIME::Builder.build do |b|
      b.text("t").inline(
        "a.png",
        Bytes[1],
        content_id: "a",
      )
    end
    message.parts.map(&.content_type).should eq(%w[text/plain image/png])
  end

  it "builds an empty text message without content" do
    message = MIME::Builder.build { }
    message.content_type.should eq("text/plain")
    message.text.should eq("")
  end

  it "chooses the transfer encoding per part" do
    message = MIME::Builder.build do |b|
      b.text "Grüße aus Köln, sagt John"
      b.html "日本語のテキスト"
      b.attach "notes.txt", "line\r\n"
      b.attach "unix.txt", "line\n"
    end
    alternative = message.parts[0]
    alternative.parts[0].transfer_encoding.should eq("quoted-printable")
    alternative.parts[1].transfer_encoding.should eq("base64")
    message.parts[1].transfer_encoding.should eq("7bit")
    message.parts[2].transfer_encoding.should eq("base64")
    message.parts[2].decoded_body.should eq("line\n".to_slice)
  end

  it "encodes non-ASCII headers and file names" do
    message = MIME::Builder.build do |b|
      b.from MIME::Address.new("Jöhn Doe", "john@example.com")
      b.to "Jäne <jane@example.com>"
      b.subject "Grüße"
      b.header "X-Note", "café"
      b.attach "Bericht für Jänner.pdf", "x"
    end
    output = message.to_s
    output.ascii_only?.should be_true
    parsed = MIME::Message.parse(output)
    parsed.from.should eq([MIME::Address.new("Jöhn Doe", "john@example.com")])
    parsed.to.first.name.should eq("Jäne")
    parsed.subject.should eq("Grüße")
    MIME::EncodedWord.decode(parsed.headers["X-Note"]).should eq("café")
    parsed.attachments.first.filename.should eq("Bericht für Jänner.pdf")
  end

  it "never serializes Bcc but keeps it for the envelope" do
    message = MIME::Builder.build do |b|
      b.from "john@example.com"
      b.to "jane@example.com"
      b.cc "Jane <JANE@example.com>", "carol@example.com"
      b.bcc "secret@example.com"
    end
    message.envelope_recipients.should eq(["jane@example.com", "carol@example.com", "secret@example.com"])
    message.to_s.should_not contain("secret")
    message.to_s.should_not contain("Bcc")
  end

  it "respects given Date, Message-ID and threading headers" do
    time = Time.utc(2025, 1, 2, 3, 4, 5)
    message = MIME::Builder.build do |b|
      b.date time
      b.message_id "<given@example.com>"
      b.in_reply_to "parent@example.com"
      b.references ["root@example.com", "<parent@example.com>"]
    end
    message.headers["Date"].should eq("Thu, 2 Jan 2025 03:04:05 +0000")
    message.message_id.should eq("given@example.com")
    message.headers["In-Reply-To"].should eq("<parent@example.com>")
    message.headers["References"].should eq("<root@example.com> <parent@example.com>")
  end

  it "uses unique boundaries that do not occur in the content" do
    message = MIME::Builder.build { |b| b.text("a").html("b").attach("x.txt", "--=_ in content") }
    boundaries = message.all_parts.compact_map(&.boundary)
    boundaries.size.should eq(2)
    boundaries.uniq.size.should eq(2)
    boundaries.each(&.should(start_with("=_")))
  end

  it "round-trips build -> to_s -> parse" do
    pdf = Bytes.new(3000) { |i| (i * 7 % 256).to_u8 }
    original = MIME::Builder.build do |b|
      b.from "John Doe <john@example.com>"
      b.to "jane@example.com"
      b.subject "Round trip ✓"
      b.text "Plain text with ünïcödé and a long line #{"x" * 1200}\nend"
      b.html "<p>HTML</p>"
      b.inline "logo.png", Bytes[1, 2, 3], content_id: "logo"
      b.attach "report.pdf", pdf
      b.attach "forwarded.eml", "Subject: inner\r\n\r\nInner body\r\n", content_type: "message/rfc822"
    end
    output = original.to_s
    crlf_only?(output).should be_true
    output.each_line(&.chomp.bytesize.should(be <= 998))
    parsed = MIME::Message.parse(output)
    parsed.warnings.should be_empty
    parsed.all_parts.flat_map(&.warnings).should be_empty
    parsed.subject.should eq("Round trip ✓")
    parsed.text_body.should_not(be_nil).text.should eq("Plain text with ünïcödé and a long line #{"x" * 1200}\nend")
    parsed.html_body.should_not(be_nil).text.should eq("<p>HTML</p>")
    parsed.find_by_content_id("logo").should_not(be_nil).decoded_body.should eq(Bytes[1, 2, 3])
    parsed.attachments.map(&.filename).should eq(["report.pdf", "forwarded.eml"])
    parsed.attachments[0].decoded_body.should eq(pdf)
    parsed.attachments[1].message.should_not(be_nil).subject.should eq("inner")
    parsed.to_s.should eq(output)
  end
end
