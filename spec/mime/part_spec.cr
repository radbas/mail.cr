require "./mime_helper"

include Radbas::Mail

private def part(headers : String, body = "")
  MIME::Part.new(MIME::Headers.parse(headers), body.to_slice)
end

describe MIME::Part do
  describe "accessors" do
    it "has defaults" do
      p = MIME::Part.new
      p.content_type.should eq("text/plain")
      p.media_type.should eq("text")
      p.sub_type.should eq("plain")
      p.charset.should eq("us-ascii")
      p.transfer_encoding.should eq("7bit")
      p.disposition.should be_nil
      p.filename.should be_nil
      p.content_id.should be_nil
      p.multipart?.should be_false
      p.attachment?.should be_false
    end

    it "reads Content-Type, Content-Disposition and Content-ID" do
      p = part("Content-Type: Image/PNG; name=\"a.png\"\nContent-Disposition: INLINE\n" \
               "Content-ID: < logo@example.com >\nContent-Transfer-Encoding: BASE64")
      p.content_type.should eq("image/png")
      p.charset.should be_nil
      p.filename.should eq("a.png")
      p.disposition.should eq("inline")
      p.content_id.should eq("logo@example.com")
      p.transfer_encoding.should eq("base64")
    end

    it "prefers the disposition filename" do
      part("Content-Type: application/pdf; name=a.pdf\nContent-Disposition: attachment; filename=b.pdf").filename.should eq("b.pdf")
    end

    it "treats a malformed or boundary-less multipart type as text/plain" do
      part("Content-Type: multipart/mixed").content_type.should eq("text/plain")
      part("Content-Type: garbage").content_type.should eq("text/plain")
      part("Content-Type: multipart/mixed; boundary=x").multipart?.should be_true
    end
  end

  describe "#attachment?" do
    it "follows disposition, filename, type and Content-ID" do
      part("Content-Disposition: attachment").attachment?.should be_true
      part("Content-Type: text/plain; name=a.txt").attachment?.should be_true
      part("Content-Type: application/pdf").attachment?.should be_true
      part("Content-Type: image/png\nContent-ID: <x>").attachment?.should be_false
      part("Content-Type: image/png\nContent-Disposition: inline").attachment?.should be_false
      part("Content-Type: image/png\nContent-Disposition: inline; filename=a.png").attachment?.should be_true
      part("Content-Type: text/html").attachment?.should be_false
    end
  end

  describe "#decoded_body and #text" do
    it "decodes base64 and quoted-printable" do
      part("Content-Transfer-Encoding: base64", "SGVsbG8=").decoded_body.should eq("Hello".to_slice)
      part("Content-Transfer-Encoding: quoted-printable", "a=3Db").decoded_body.should eq("a=b".to_slice)
    end

    it "keeps unknown transfer encodings with a warning" do
      p = part("Content-Transfer-Encoding: x-uuencode", "begin")
      p.decoded_body.should eq("begin".to_slice)
      p.warnings.should eq(["unknown transfer encoding x-uuencode"])
    end

    it "converts the charset, line endings and strips a BOM" do
      part("Content-Type: text/plain; charset=iso-8859-1", "Gr\xFC\xDFe\r\nJohn").text.should eq("Grüße\nJohn")
      part("Content-Type: text/plain; charset=utf-8", "\u{FEFF}Hi").text.should eq("Hi")
    end

    it "records each warning once" do
      p = part("Content-Type: text/plain; charset=utf-8", "a\xFFb")
      p.text.should eq("a�b")
      p.text
      p.warnings.should eq(["invalid UTF-8 data replaced"])
    end

    it "unwraps format=flowed unless asked not to" do
      p = part("Content-Type: text/plain; format=flowed; delsp=yes", "Hel \r\nlo\r\n")
      p.text.should eq("Hello\n")
      p.text(flowed: false).should eq("Hel \nlo\n")
    end

    it "is lazy and recomputed when the body changes" do
      p = part("Content-Transfer-Encoding: base64", "YQ==")
      p.decoded_body.should eq("a".to_slice)
      p.body = "Yg==".to_slice
      p.decoded_body.should eq("b".to_slice)
    end
  end

  describe "#to_s" do
    it "serializes leaves with CRLF" do
      part("Content-Type: text/plain", "a\nb\r\nc").to_s.should eq("Content-Type: text/plain\r\n\r\na\r\nb\r\nc")
    end

    it "keeps binary bodies byte-exact" do
      part("Content-Transfer-Encoding: binary", "a\nb").to_s.should end_with("\r\n\r\na\nb")
    end

    it "serializes multiparts with preamble and epilogue" do
      root = part("Content-Type: multipart/mixed; boundary=XX")
      root.parts = [part("Content-Type: text/plain", "one"), part("Content-Type: text/html", "<b>two</b>")]
      root.preamble = "preamble"
      root.epilogue = "epilogue"
      root.to_s.should eq("Content-Type: multipart/mixed; boundary=XX\r\n\r\npreamble\r\n--XX\r\nContent-Type: text/plain\r\n\r\none\r\n" \
                          "--XX\r\nContent-Type: text/html\r\n\r\n<b>two</b>\r\n--XX--\r\nepilogue")
    end
  end

  it "lists all parts depth-first" do
    root = part("Content-Type: multipart/mixed; boundary=a")
    inner = part("Content-Type: multipart/alternative; boundary=b")
    inner.parts = [part("Content-Type: text/plain"), part("Content-Type: text/html")]
    root.parts = [inner, part("Content-Type: application/pdf")]
    root.all_parts.map(&.content_type).should eq(%w[multipart/mixed multipart/alternative text/plain text/html application/pdf])
  end
end
