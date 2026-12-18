require "./mime_helper"

include Radbas::Mail

describe MIME::Headers do
  it "is ordered, case-insensitive and multi-valued" do
    headers = MIME::Headers.new
    headers.add("Received", "a").add("Subject", "Hi").add("received", "b")
    headers["RECEIVED"].should eq("a")
    headers.all("Received").should eq(["a", "b"])
    headers["X-Missing"]?.should be_nil
    expect_raises(KeyError) { headers["X-Missing"] }
    headers["received"] = "c"
    headers.to_a.should eq([{"received", "c"}, {"Subject", "Hi"}])
    headers.delete("SUBJECT")
    headers.has_key?("Subject").should be_false
    headers.size.should eq(1)
  end

  it "parses with unfolding, bare LF and raw UTF-8" do
    warnings = [] of String
    text = "Subject: one\r\n  two\n\tthree\r\nX-Name: Grüße\nnot a header\nTo:\n john@example.com\n"
    headers = MIME::Headers.parse(text, warnings)
    headers["Subject"].should eq("one  two\tthree")
    headers["X-Name"].should eq("Grüße")
    headers["To"].should eq("john@example.com")
    warnings.should eq(["header line without colon: not a header"])
  end

  it "warns about a leading continuation line" do
    warnings = [] of String
    MIME::Headers.parse(" orphan\nSubject: x", warnings)["Subject"].should eq("x")
    warnings.size.should eq(1)
  end

  describe "#to_s" do
    it "writes CRLF and folds at whitespace within 78 characters" do
      headers = MIME::Headers.new
      headers.add("Subject", (["word"] * 40).join(' '))
      output = headers.to_s
      output.should end_with("\r\n")
      lines = output.chomp("\r\n").split("\r\n")
      lines.size.should be > 1
      lines.each(&.size.should(be <= 78))
      lines[1..].each(&.should(start_with(' ')))
      MIME::Headers.parse(output)["Subject"].should eq((["word"] * 40).join(' '))
    end

    it "never splits encoded words" do
      subject = MIME::EncodedWord.encode("日本語のテキスト" * 6)
      headers = MIME::Headers.new
      headers.add("Subject", subject)
      headers.to_s.split("\r\n").each do |line|
        line.strip.split(' ').each { |word| (word.starts_with?("=?") == word.ends_with?("?=")).should be_true }
      end
    end

    it "leaves unbreakable values alone up to the hard limit" do
      headers = MIME::Headers.new
      headers.add("X-Token", "a" * 100)
      headers.to_s.should eq("X-Token: #{"a" * 100}\r\n")
      headers["X-Token"] = "a" * 2000
      headers.to_s.split("\r\n").map(&.size).should eq([997, 998, 16, 0])
    end

    it "removes line breaks from values" do
      headers = MIME::Headers.new
      headers.add("Subject", "evil\r\nBcc: victim@example.com")
      headers.to_s.should eq("Subject: evil Bcc: victim@example.com\r\n")
    end

    it "writes all but the excluded fields" do
      headers = MIME::Headers.new
      headers.add("To", "a@example.com").add("Bcc", "b@example.com")
      io = IO::Memory.new
      headers.write(io, except: {"bcc"})
      io.to_s.should eq("To: a@example.com\r\n")
    end
  end

  describe ".parse_parameters" do
    it "parses tokens and quoted strings" do
      value, params = MIME::Headers.parse_parameters(%(Text/Plain; Charset="utf-8"; format=flowed; name="a \\"b\\"; c"))
      value.should eq("Text/Plain")
      params.should eq({"charset" => "utf-8", "format" => "flowed", "name" => %(a "b"; c)})
    end

    it "decodes the RFC 2231 examples" do
      _, params = MIME::Headers.parse_parameters(%(message/external-body; access-type=URL;\
        URL*0="ftp://";\
        URL*1="cs.utk.edu/pub/moore/bulk-mailer/bulk-mailer.tar"))
      params["url"].should eq("ftp://cs.utk.edu/pub/moore/bulk-mailer/bulk-mailer.tar")
      _, params = MIME::Headers.parse_parameters("application/x-stuff; title*=us-ascii'en-us'This%20is%20%2A%2A%2Afun%2A%2A%2A")
      params["title"].should eq("This is ***fun***")
      _, params = MIME::Headers.parse_parameters(%(application/x-stuff; title*0*=us-ascii'en'This%20is%20even%20more%20;\
        title*1*=%2A%2A%2Afun%2A%2A%2A%20; title*2="isn't it!"))
      params["title"].should eq("This is even more ***fun*** isn't it!")
    end

    it "decodes RFC 2231 charsets and sorts continuations" do
      _, params = MIME::Headers.parse_parameters("attachment; filename*1*=K%F6ln.txt; filename*0*=iso-8859-1''Gr%FC%DFe%20")
      params["filename"].should eq("Grüße Köln.txt")
      _, params = MIME::Headers.parse_parameters("attachment; filename*=UTF-8''%E2%82%AC%20rates.pdf; filename=\"fallback.pdf\"")
      params["filename"].should eq("€ rates.pdf")
    end

    it "decodes RFC 2047 encoded words in values" do
      _, params = MIME::Headers.parse_parameters(%(attachment; filename="=?UTF-8?Q?Gr=C3=BC=C3=9Fe.txt?="))
      params["filename"].should eq("Grüße.txt")
    end

    it "is lenient with junk" do
      value, params = MIME::Headers.parse_parameters(%(text/plain;; charset=utf-8 ; =x; name="unterminated))
      value.should eq("text/plain")
      params.should eq({"charset" => "utf-8", "name" => "unterminated"})
      MIME::Headers.parse_parameters("").should eq({"", {} of String => String})
    end
  end

  describe ".format_parameters" do
    it "uses tokens or quoted strings for short ASCII" do
      MIME::Headers.format_parameters("text/plain", {"charset" => "utf-8", "name" => %(my "file".txt)})
        .should eq(%(text/plain; charset=utf-8; name="my \\"file\\".txt"))
    end

    it "uses RFC 2231 for non-ASCII and long values and round-trips" do
      short = MIME::Headers.format_parameters("attachment", {"filename" => "Grüße.txt"})
      short.should eq("attachment; filename*=utf-8''Gr%C3%BC%C3%9Fe.txt")
      long_name = "Bericht für das sehr lange Projekt mit noch längerem Namen 2025.pdf"
      long = MIME::Headers.format_parameters("attachment", {"filename" => long_name})
      long.should contain("filename*0*=utf-8''")
      long.should contain("filename*1*=")
      MIME::Headers.parse_parameters(long)[1]["filename"].should eq(long_name)
      MIME::Headers.fold("Content-Disposition: #{long}").split("\r\n").each(&.size.should(be <= 78))
    end
  end
end
