require "./imap_helper"

private def body(text : String) : IMAP::BodyStructure
  IMAP::BodyStructure.from(parse_value(text))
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
