require "./mime_helper"

include Radbas::Mail

describe MIME::EncodedWord do
  describe ".decode" do
    it "decodes the RFC 2047 §8 examples" do
      {
        "(=?ISO-8859-1?Q?a?=)"                           => "(a)",
        "(=?ISO-8859-1?Q?a?= b)"                         => "(a b)",
        "(=?ISO-8859-1?Q?a?= =?ISO-8859-1?Q?b?=)"        => "(ab)",
        "(=?ISO-8859-1?Q?a?=  =?ISO-8859-1?Q?b?=)"       => "(ab)",
        "(=?ISO-8859-1?Q?a?=\r\n    =?ISO-8859-1?Q?b?=)" => "(ab)",
        "(=?ISO-8859-1?Q?a_b?=)"                         => "(a b)",
        "(=?ISO-8859-1?Q?a?= =?ISO-8859-2?Q?_b?=)"       => "(a b)",
      }.each do |input, output|
        MIME::EncodedWord.decode(input).should eq(output)
      end
    end

    it "decodes the RFC 2047 §8 header examples" do
      MIME::EncodedWord.decode("=?US-ASCII?Q?Keith_Moore?=").should eq("Keith Moore")
      MIME::EncodedWord.decode("=?ISO-8859-1?Q?Keld_J=F8rn_Simonsen?=").should eq("Keld Jørn Simonsen")
      MIME::EncodedWord.decode("=?ISO-8859-1?Q?Andr=E9?= Pirard").should eq("André Pirard")
      MIME::EncodedWord.decode("=?ISO-8859-1?B?SWYgeW91IGNhbiByZWFkIHRoaXMgeW8=?= =?ISO-8859-2?B?dSB1bmRlcnN0YW5kIHRoZSBleGFtcGxlLg==?=")
        .should eq("If you can read this you understand the example.")
    end

    it "accepts an RFC 2231 language suffix and lowercase encodings" do
      MIME::EncodedWord.decode("=?US-ASCII*EN?q?Keith_Moore?=").should eq("Keith Moore")
    end

    it "joins a multibyte character split across words" do
      MIME::EncodedWord.decode("=?UTF-8?B?w6Q=?= =?UTF-8?B?w7Y=?= =?utf-8?Q?=C3?= =?utf-8?Q?=BC?=").should eq("äöü")
    end

    it "decodes words that are not separated by whitespace" do
      MIME::EncodedWord.decode("=?UTF-8?Q?a?==?UTF-8?Q?b?=").should eq("ab")
    end

    it "leaves malformed words and plain text alone" do
      MIME::EncodedWord.decode("=?UTF-8?X?abc?= and =?broken").should eq("=?UTF-8?X?abc?= and =?broken")
      MIME::EncodedWord.decode("plain").should eq("plain")
    end

    it "decodes legacy charsets through the alias table" do
      MIME::EncodedWord.decode("=?ks_c_5601-1987?B?vsiz58fPvLy/5A==?=").should eq("안녕하세요")
      MIME::EncodedWord.decode("=?gb2312?B?xOO6ww==?=").should eq("你好")
    end

    it "warns about unknown charsets and still returns text" do
      warnings = [] of String
      MIME::EncodedWord.decode("=?x-bogus?Q?caf=C3=A9?=", warnings).should eq("café")
      warnings.should eq([%(unknown charset "x-bogus")])
    end
  end

  describe ".encode" do
    it "leaves ASCII text unchanged" do
      MIME::EncodedWord.encode("Hello John").should eq("Hello John")
    end

    it "encodes only the words that need it" do
      encoded = MIME::EncodedWord.encode("Grüße aus Köln")
      encoded.should end_with(" aus =?UTF-8?Q?K=C3=B6ln?=")
      MIME::EncodedWord.decode(encoded).should eq("Grüße aus Köln")
    end

    it "uses Q for mostly-ASCII and B for other text" do
      MIME::EncodedWord.encode("Jürgen").should eq("=?UTF-8?Q?J=C3=BCrgen?=")
      MIME::EncodedWord.encode("日本語").should eq("=?UTF-8?B?5pel5pys6Kqe?=")
    end

    it "splits long text into words of at most 75 characters without splitting characters" do
      text = "日本語のテキストはとても長いので複数の単語に分割する必要があります" * 2
      encoded = MIME::EncodedWord.encode(text)
      encoded.split(' ').each(&.size.should(be <= 75))
      MIME::EncodedWord.decode(encoded).should eq(text)
      encoded.split(' ').each { |word| MIME::EncodedWord.decode(word).valid_encoding?.should be_true }
    end

    it "encodes text that looks like an encoded word" do
      MIME::EncodedWord.decode(MIME::EncodedWord.encode("=?x?=")).should eq("=?x?=")
    end

    it "encodes specials in phrases" do
      MIME::EncodedWord.encode("Jöhn Doe, Jr.", phrase: true).should eq("=?UTF-8?Q?J=C3=B6hn_Doe=2C?= Jr.")
    end

    it "round-trips random text" do
      ["Ünïcödé ünd Spaß", "ä  ö", "ä   b  c", " ü ", "emoji 🎉 party", "Ελληνικά κείμενο εδώ", "mixed ascii and 中文"].each do |text|
        MIME::EncodedWord.decode(MIME::EncodedWord.encode(text)).should eq(text)
      end
    end
  end
end

describe MIME::Charset do
  it "decodes ISO-8859-1 as Windows-1252" do
    MIME::Charset.decode(Bytes[0x93, 0x43, 0x61, 0x66, 0xE9, 0x94], "iso-8859-1").should eq("“Café”")
    MIME::Charset.decode(Bytes[0xE9], "latin1").should eq("é")
  end

  it "replaces invalid UTF-8 with a warning" do
    warnings = [] of String
    MIME::Charset.decode(Bytes[0x61, 0xFF, 0x62], "UTF-8", warnings).should eq("a�b")
    warnings.should eq(["invalid UTF-8 data replaced"])
  end

  it "reads 8-bit data in US-ASCII as Windows-1252" do
    MIME::Charset.decode(Bytes[0x66, 0xFC, 0x72], "us-ascii").should eq("für")
  end

  it "maps legacy names" do
    MIME::Charset.decode("שלום".encode("ISO-8859-8"), "iso-8859-8-i").should eq("שלום")
    MIME::Charset.decode("สวัสดี".encode("CP874"), "windows-874").should eq("สวัสดี")
    MIME::Charset.decode("こんにちは".encode("CP932"), "shift_jis").should eq("こんにちは")
    MIME::Charset.decode("Grüße".encode("CP850"), "cp-850").should eq("Grüße")
  end

  it "skips bytes that are invalid in the charset" do
    warnings = [] of String
    MIME::Charset.decode(Bytes[0x41, 0xC8, 0x42], "ISO-8859-8", warnings).should eq("AB")
    warnings.should eq(["invalid ISO-8859-8 data skipped"])
  end

  it "falls back for unknown charsets" do
    MIME::Charset.decode("ok ü".to_slice, "x-unknown").should eq("ok ü")
    MIME::Charset.decode(Bytes[0xFC], "x-mystery").should eq("ü")
  end
end
