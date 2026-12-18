require "./mime_helper"

include Radbas::Mail

describe MIME::Encoding do
  describe ".base64_encode" do
    it "encodes the RFC 4648 vectors" do
      {"" => "", "f" => "Zg==\r\n", "fo" => "Zm8=\r\n", "foo" => "Zm9v\r\n", "foobar" => "Zm9vYmFy\r\n"}.each do |input, output|
        MIME::Encoding.base64_encode(input).should eq(output)
      end
    end

    it "wraps at 76 characters with CRLF" do
      encoded = MIME::Encoding.base64_encode(Bytes.new(100, 0xAB_u8))
      lines = encoded.split("\r\n")
      lines[0].size.should eq(76)
      lines[-1].should eq("")
      encoded.should_not contain("\n\n")
    end
  end

  describe ".base64_decode" do
    it "round-trips binary data" do
      data = Bytes.new(256) { |i| i.to_u8 }
      MIME::Encoding.base64_decode(MIME::Encoding.base64_encode(data)).should eq(data)
    end

    it "ignores line breaks and spaces and accepts missing padding" do
      String.new(MIME::Encoding.base64_decode("Zm9v\r\nYmFy IGJh\nZg")).should eq("foobar baf")
    end

    it "skips garbage with a warning" do
      warnings = [] of String
      String.new(MIME::Encoding.base64_decode("Zm9v!!YmFy", warnings)).should eq("foobar")
      warnings.should eq(["invalid characters in base64 data"])
    end

    it "decodes concatenated padded blocks" do
      String.new(MIME::Encoding.base64_decode("YQ==YmM=")).should eq("abc")
    end

    it "reports a dangling character" do
      warnings = [] of String
      String.new(MIME::Encoding.base64_decode("Zm9vY", warnings)).should eq("foo")
      warnings.should eq(["truncated base64 data"])
    end
  end

  describe ".qp_encode" do
    it "escapes =, 8-bit bytes and trailing whitespace" do
      MIME::Encoding.qp_encode("a=b Grüße \r\nx\t").should eq("a=3Db Gr=C3=BC=C3=9Fe=20\r\nx=09")
    end

    it "turns LF and CRLF into hard CRLF breaks in text mode" do
      MIME::Encoding.qp_encode("a\nb\r\nc").should eq("a\r\nb\r\nc")
    end

    it "keeps CR and LF as escapes in binary mode" do
      MIME::Encoding.qp_encode(Bytes[0x61, 0x0D, 0x0A, 0x00], text: false).should eq("a=0D=0A=00")
    end

    it "keeps lines within 76 characters with soft breaks" do
      encoded = MIME::Encoding.qp_encode("x" * 200 + "ü" * 50)
      encoded.split("\r\n").each(&.size.should(be <= 76))
      String.new(MIME::Encoding.qp_decode(encoded)).should eq("x" * 200 + "ü" * 50)
    end

    it "never splits an escape" do
      encoded = MIME::Encoding.qp_encode("é" * 40)
      encoded.split("\r\n").each { |line| line.rchop('=').size.should eq(line.rchop('=').size // 3 * 3) }
    end
  end

  describe ".qp_decode" do
    it "decodes the RFC 2045 soft line break" do
      String.new(MIME::Encoding.qp_decode("Now's the time =\r\nfor all folk")).should eq("Now's the time for all folk")
    end

    it "accepts lowercase hex, soft breaks with trailing blanks and bare LF" do
      String.new(MIME::Encoding.qp_decode("Gr=c3=bc=C3=9Fe =  \nwelt\n")).should eq("Grüße welt\n")
    end

    it "strips transport whitespace at line ends but keeps encoded whitespace" do
      String.new(MIME::Encoding.qp_decode("a  \r\nb=20\r\n")).should eq("a\r\nb \r\n")
    end

    it "keeps invalid escapes literally with a warning" do
      warnings = [] of String
      String.new(MIME::Encoding.qp_decode("100% =ZZ =4", warnings)).should eq("100% =ZZ =4")
      warnings.should eq(["invalid quoted-printable escape"])
    end

    it "round-trips binary data in binary mode" do
      data = Bytes.new(256) { |i| i.to_u8 }
      MIME::Encoding.qp_decode(MIME::Encoding.qp_encode(data, text: false)).should eq(data)
    end
  end

  describe ".choose" do
    it "uses 7bit for short-lined ASCII with CRLF" do
      MIME::Encoding.choose("hello\r\nworld".to_slice, text: true).should eq("7bit")
    end

    it "uses quoted-printable for mostly-ASCII text and long lines" do
      MIME::Encoding.choose("Grüße aus Köln, sagt John".to_slice, text: true).should eq("quoted-printable")
      MIME::Encoding.choose(("x" * 1000).to_slice, text: true).should eq("quoted-printable")
    end

    it "uses base64 for mostly non-ASCII text and binary data" do
      MIME::Encoding.choose("日本語のテキスト".to_slice, text: true).should eq("base64")
      MIME::Encoding.choose(Bytes[0, 1, 2, 255], text: false).should eq("base64")
      MIME::Encoding.choose("a\nb".to_slice, text: false).should eq("base64")
    end
  end
end
