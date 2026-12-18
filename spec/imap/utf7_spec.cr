require "./imap_helper"

describe IMAP::UTF7 do
  it "encodes and decodes RFC 3501 examples" do
    IMAP::UTF7.encode("~peter/mail/台北/日本語").should eq("~peter/mail/&U,BTFw-/&ZeVnLIqe-")
    IMAP::UTF7.decode("~peter/mail/&U,BTFw-/&ZeVnLIqe-").should eq("~peter/mail/台北/日本語")
  end

  it "handles a single non-ASCII character" do
    IMAP::UTF7.encode("☺").should eq("&Jjo-")
    IMAP::UTF7.decode("&Jjo-").should eq("☺")
    IMAP::UTF7.encode("Entwürfe").should eq("Entw&APw-rfe")
    IMAP::UTF7.decode("Entw&APw-rfe").should eq("Entwürfe")
  end

  it "escapes the ampersand" do
    IMAP::UTF7.encode("Tom & Jerry").should eq("Tom &- Jerry")
    IMAP::UTF7.decode("Tom &- Jerry").should eq("Tom & Jerry")
  end

  it "encodes characters outside the BMP as surrogate pairs" do
    IMAP::UTF7.encode("😀").should eq("&2D3eAA-")
    IMAP::UTF7.decode("&2D3eAA-").should eq("😀")
  end

  it "round-trips mixed names" do
    ["INBOX", "Sent Items", "Données/Été", "a&b/ü&ö", "日本語 & 😀", ""].each do |name|
      IMAP::UTF7.decode(IMAP::UTF7.encode(name)).should eq(name)
    end
  end

  it "is lenient when decoding invalid input" do
    IMAP::UTF7.decode("&").should eq("&")
    IMAP::UTF7.decode("a&Jjo").should eq("a&Jjo")
    IMAP::UTF7.decode("&!!!-").should eq("&!!!-")
    IMAP::UTF7.decode("&2D0-").should eq("&2D0-") # lone surrogate
    IMAP::UTF7.decode("Größe").should eq("Größe") # raw UTF-8 passes through
  end
end
