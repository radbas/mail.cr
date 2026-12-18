require "./mime_helper"

include Radbas::Mail

private def fixture(name : String) : MIME::Message
  MIME::Message.parse(File.read("#{MIME_FIXTURES}/#{name}").to_slice)
end

private def all_warnings(message : MIME::Message) : Array(String)
  message.all_parts.flat_map(&.warnings)
end

describe "malformed mail corpus" do
  it "parses every fixture without raising and re-serializes it" do
    files = Dir.glob("#{MIME_FIXTURES}/*.eml").sort
    files.size.should be >= 15
    files.each do |file|
      message = MIME::Message.parse(File.read(file).to_slice)
      message.all_parts.each { |part| part.text; part.filename; part.attachment? }
      message.subject; message.from; message.date; message.text_body; message.attachments
      MIME::Message.parse(message.to_s).all_parts.size.should eq(message.all_parts.size)
    end
  end

  it "bare_lf.eml: splits a multipart with LF line endings" do
    message = fixture("bare_lf.eml")
    message.text_body.should_not(be_nil).text.should eq("Hello Jane,\nplain text.")
    message.html_body.should_not(be_nil).text.should eq("<p>Hello Jane</p>")
    message.to_s.should_not match(/(?<!\r)\n/)
  end

  it "missing_closing_boundary.eml: keeps the unterminated last part" do
    message = fixture("missing_closing_boundary.eml")
    message.warnings.should eq(["missing closing boundary"])
    message.text_body.should_not(be_nil).text.should eq("First part.")
    message.attachments.first.text.should eq("Second part, never closed.\n")
  end

  it "missing_boundary_param.eml: reads the multipart as text" do
    message = fixture("missing_boundary_param.eml")
    message.content_type.should eq("text/plain")
    message.text.should eq("Just some text that cannot be split.\n")
    message.warnings.should eq(["multipart without boundary, read as text/plain"])
  end

  it "raw_8bit_headers.eml: keeps UTF-8 headers and reads others as Windows-1252" do
    message = fixture("raw_8bit_headers.eml")
    message.subject.should eq("Grüße from raw UTF-8")
    message.from.should eq([MIME::Address.new("Jürgen", "juergen@example.com")])
    message.text.should eq("Hallo John, grüße!\n")
    message.warnings.first.should contain("8-bit header")
  end

  it "unknown_charset.eml: falls back to Windows-1252" do
    message = fixture("unknown_charset.eml")
    message.text.should eq("Café crème\n")
    message.warnings.should contain(%(unknown charset "x-klingon"))
  end

  it "broken_base64.eml: decodes around garbage" do
    message = fixture("broken_base64.eml")
    message.text.should eq("Hello John, broken base64")
    message.warnings.should eq(["invalid characters in base64 data"])
  end

  it "broken_qp.eml: keeps invalid escapes and handles soft breaks" do
    message = fixture("broken_qp.eml")
    message.text.should eq("Grüße =ZZ invalid escape, \nsoft break and 100% = done")
    message.warnings.should eq(["invalid quoted-printable escape"])
  end

  it "truncated.eml: returns what arrived" do
    message = fixture("truncated.eml")
    message.text_body.should_not(be_nil).text.should eq("See attachment.")
    pdf = message.attachments.first
    pdf.filename.should eq("report.pdf")
    String.new(pdf.decoded_body).should start_with("%PDF-1.4 fake pdf content")
    all_warnings(message).should eq(["missing closing boundary", "truncated base64 data"])
  end

  it "nested_rfc822.eml: parses the embedded message" do
    message = fixture("nested_rfc822.eml")
    message.text_body.should_not(be_nil).text.should eq("See the forwarded message.")
    attachment = message.attachments.first
    attachment.filename.should eq("lunch.eml")
    inner = attachment.message.should_not(be_nil)
    inner.subject.should eq("Lunch")
    inner.message_id.should eq("lunch-1@example.com")
    inner.text_body.should_not(be_nil).text.should eq("Lunch at noon?")
    inner.html_body.should_not(be_nil).text.should eq("<p>Lunch at noon?</p>")
  end

  it "encoded_word_filename.eml: decodes RFC 2047 file names" do
    message = fixture("encoded_word_filename.eml")
    message.attachments.map(&.filename).should eq(["Bericht für Jänner.pdf"])
    message.attachments.first.decoded_body.should eq(Bytes[0, 1, 2])
  end

  it "rfc2231_filename.eml: decodes RFC 2231 continuations and charset" do
    message = fixture("rfc2231_filename.eml")
    message.attachments.map(&.filename).should eq(["Grüße aus Köln.pdf"])
    String.new(message.attachments.first.decoded_body).should eq("%PDF")
  end

  it "outlook_related.eml: handles Outlook's related/alternative structure" do
    message = fixture("outlook_related.eml")
    message.subject.should eq("안녕하세요")
    message.from.should eq([MIME::Address.new("Doe, John", "john@example.com")])
    message.to.map(&.email).should eq(["jane@example.com", "alice@example.com", "bob@example.com"])
    message.date.should eq(Time.utc(2025, 2, 13, 8, 30))
    message.preamble.should eq("This is a multipart message in MIME format.\r\n")
    message.text_body.should_not(be_nil).text.should eq("Café “quoted”\n")
    message.html_body.should_not(be_nil).text.should contain(%(<img src="cid:image001.png@01D0">))
    message.find_by_content_id("image001.png@01D0").should_not(be_nil).filename.should eq("image001.png")
    message.attachments.should be_empty
    all_warnings(message).should be_empty
  end

  it "empty.eml: yields an empty message" do
    message = fixture("empty.eml")
    message.headers.empty?.should be_true
    message.text.should eq("")
    message.warnings.should eq(["empty message"])
  end

  it "header_only.eml: has headers and an empty body" do
    message = fixture("header_only.eml")
    message.subject.should eq("Only headers")
    message.message_id.should eq("only@example.com")
    message.text.should eq("")
    message.warnings.should be_empty
  end

  it "no_header_separator.eml: starts the body at the first non-header line" do
    message = fixture("no_header_separator.eml")
    message.subject.should eq("No separator")
    message.text.should eq("This line starts the body.\nSecond line.\n")
    message.warnings.should eq(["missing empty line after header"])
  end

  it "flowed.eml: unwraps format=flowed with DelSp" do
    message = fixture("flowed.eml")
    message.text.should eq("This is a long paragraph that was wrapped.\n" \
                           "> Quoted text that was wrapped as well.\nFrom the stuffed line.\n-- \nJohn\n")
  end
end
