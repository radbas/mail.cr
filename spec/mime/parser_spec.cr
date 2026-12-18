require "./mime_helper"

include Radbas::Mail

describe "Message.parse" do
  it "parses Bytes and String" do
    MIME::Message.parse("Subject: a\r\n\r\nbody".to_slice).body.should eq("body".to_slice)
    MIME::Message.parse("Subject: a\n\nbody").text.should eq("body")
  end

  it "keeps the raw transfer-encoded body" do
    message = MIME::Message.parse("Content-Transfer-Encoding: base64\n\nSGVs\nbG8=\n")
    String.new(message.body).should eq("SGVs\nbG8=\n")
    message.text.should eq("Hello")
  end

  it "splits multiparts with preamble and epilogue" do
    message = MIME::Message.parse("Content-Type: multipart/mixed; boundary=\"b\"\r\n\r\npre\r\n--b\r\n\r\none\r\n" \
                                  "--b\r\nContent-Type: text/html\r\n\r\ntwo\r\n\r\n--b--\r\nepi\r\n")
    message.preamble.should eq("pre")
    message.epilogue.should eq("epi\r\n")
    message.parts.map(&.text).should eq(["one", "two\n"])
    message.parts[1].content_type.should eq("text/html")
  end

  it "does not mistake a longer boundary for its prefix" do
    mail = "Content-Type: multipart/mixed; boundary=b\n\n--b\n" \
           "Content-Type: multipart/alternative; boundary=b2\n\n--b2\n\ninner\n--b2--\n--b--\n"
    message = MIME::Message.parse(mail)
    message.parts.size.should eq(1)
    message.parts[0].parts.map(&.text).should eq(["inner"])
  end

  it "ignores boundary strings that do not start a line" do
    message = MIME::Message.parse("Content-Type: multipart/mixed; boundary=b\n\n--b\n\ntext --b inside\n--b--\n")
    message.parts.map(&.text).should eq(["text --b inside"])
  end

  it "handles empty parts and missing delimiters" do
    MIME::Message.parse("Content-Type: multipart/mixed; boundary=b\n\n--b\n--b\n\nx\n--b--").parts.map(&.text).should eq(["", "x"])
    message = MIME::Message.parse("Content-Type: multipart/mixed; boundary=b\n\nno delimiters here\n")
    message.warnings.should contain("no boundary delimiter found")
    message.parts.size.should eq(1)
  end

  it "stops splitting below the depth limit" do
    depth = 60
    mail = String.build do |io|
      depth.times { |i| io << "Content-Type: multipart/mixed; boundary=b#{i}\n\n--b#{i}\n" }
      io << "Content-Type: text/plain\n\ndeep\n"
    end
    message = MIME::Message.parse(mail)
    message.all_parts.size.should eq(MIME::Parser::MAX_DEPTH + 1)
    message.all_parts.last.warnings.first.should contain("nesting deeper")
  end

  it "limits nested message/rfc822 parts" do
    mail = "Content-Type: message/rfc822\n\n" * 60 + "Subject: deepest\n\nx"
    message = MIME::Message.parse(mail)
    depth = 0
    current = message.as(MIME::Part)
    while inner = current.message
      current = inner
      depth += 1
    end
    depth.should eq(MIME::Parser::MAX_DEPTH)
  end

  it "decodes base64-encoded embedded messages" do
    inner = Base64.encode("Subject: inner\r\n\r\nhi")
    message = MIME::Message.parse("Content-Type: message/rfc822\nContent-Transfer-Encoding: base64\n\n#{inner}")
    message.message.should_not(be_nil).subject.should eq("inner")
  end

  it "skips an mbox From line" do
    message = MIME::Message.parse("From john@example.com Mon Jan 1 00:00:00 2024\nSubject: x\n\nbody")
    message.subject.should eq("x")
    message.warnings.should eq(["mbox From line skipped"])
  end

  it "reads a message without headers as body" do
    message = MIME::Message.parse("just text\nmore")
    message.headers.empty?.should be_true
    message.text.should eq("just text\nmore")
    message.warnings.should eq(["no header fields"])
  end

  it "never raises on random input" do
    random = Random.new(42)
    500.times do
      size = random.rand(0..400)
      io = IO::Memory.new
      io << "Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\n"
      alphabet = "-:\r\n =?b;"
      size.times { io.write_byte(alphabet.byte_at(random.rand(alphabet.bytesize)) | (random.rand(10) == 0 ? 0x80_u8 : 0_u8)) }
      message = MIME::Message.parse(io.to_slice)
      message.all_parts.each do |part|
        part.text
        part.filename
        part.decoded_body
      end
      message.subject
      message.from
      message.date
    end
  end

  it "never raises on random headers" do
    random = Random.new(7)
    alphabet = "From: To: Subject: Date: <>\"()\\,;:@ =?utf-8?b?q?\r\nab1"
    500.times do
      io = IO::Memory.new
      random.rand(0..300).times do
        byte = alphabet.byte_at(random.rand(alphabet.bytesize))
        byte |= 0x80_u8 if random.rand(20) == 0
        io.write_byte(byte)
      end
      message = MIME::Message.parse(io.to_slice)
      {message.subject, message.from, message.to, message.date, message.references, message.text, message.to_s}
    end
  end
end
