require "./mime_helper"

describe MIME::Charset do
  it "decodes ISO-8859-1 as Windows-1252" do
    MIME::Charset.decode(Bytes[0x93, 0x43, 0x61, 0x66, 0xE9, 0x94], "iso-8859-1").should eq("“Café”")
    MIME::Charset.decode(Bytes[0xE9], "latin1").should eq("é")
  end

  it "replaces invalid UTF-8 with a warning" do
    warnings = [] of String
    text = MIME::Charset.decode(
      Bytes[0x61, 0xFF, 0x62],
      "UTF-8",
      warnings,
    )
    text.should eq("a�b")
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
    text = MIME::Charset.decode(
      Bytes[0x41, 0xC8, 0x42],
      "ISO-8859-8",
      warnings,
    )
    text.should eq("AB")
    warnings.should eq(["invalid ISO-8859-8 data skipped"])
  end

  it "falls back for unknown charsets" do
    MIME::Charset.decode("ok ü".to_slice, "x-unknown").should eq("ok ü")
    MIME::Charset.decode(Bytes[0xFC], "x-mystery").should eq("ü")
  end
end
