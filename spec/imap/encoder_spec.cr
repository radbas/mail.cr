require "./imap_helper"

private def encode(utf8 = false, & : IMAP::Encoder ->) : Array(String | IMAP::Encoder::Literal)
  encoder = IMAP::Encoder.new(utf8)
  yield encoder
  encoder.parts
end

private def text(utf8 = false, & : IMAP::Encoder ->) : String
  parts = encode(utf8) { |encoder| yield encoder }
  parts.size.should eq(1)
  parts[0].as(String)
end

describe IMAP::Encoder do
  it "chooses atoms, quoted strings and literals" do
    text(&.astring("INBOX").astring("john@example.com").astring("").astring("NIL").astring("a b"))
      .should eq(%(INBOX john@example.com "" "NIL" "a b"))
    text(&.astring(%(pa"ss\\word))).should eq(%("pa\\"ss\\\\word"))
    text(&.astring("50%").astring("*").astring("x]").astring("(a)")).should eq(%("50%" "*" "x]" "(a)"))
    text(&.string("atom")).should eq(%("atom"))
  end

  it "sends CR, LF, 8-bit and long strings as literals" do
    parts = encode(&.atom("LOGIN").astring("john").astring("pässword"))
    parts.size.should eq(3)
    parts[0].should eq("LOGIN john ")
    literal = parts[1].as(IMAP::Encoder::Literal)
    literal.size.should eq(9)
    literal.data.should eq("pässword".to_slice)
    parts[2].should eq("")
    encode(&.string("a\r\nb"))[1].as(IMAP::Encoder::Literal).size.should eq(4)
    encode(&.string("x" * 2000))[1].as(IMAP::Encoder::Literal).size.should eq(2000)
  end

  it "quotes 8-bit strings with UTF8=ACCEPT" do
    text(true, &.astring("pässword")).should eq(%("pässword"))
  end

  it "continues after a literal" do
    parts = encode(&.atom("A").literal("xy".to_slice, 2).atom("B"))
    parts.should eq(["A ", IMAP::Encoder::Literal.new("xy".to_slice, 2), " B"])
  end

  it "builds literal prefixes" do
    literal = IMAP::Encoder::Literal.new(Bytes.new(5), 5)
    IMAP::Encoder.literal_prefix(literal, :sync).should eq({"{5}\r\n", true})
    IMAP::Encoder.literal_prefix(literal, :plus).should eq({"{5+}\r\n", false})
    IMAP::Encoder.literal_prefix(literal, :minus).should eq({"{5+}\r\n", false})
    big = IMAP::Encoder::Literal.new(Bytes.new(5000), 5000)
    IMAP::Encoder.literal_prefix(big, :minus).should eq({"{5000}\r\n", true})
    binary = IMAP::Encoder::Literal.new(
      Bytes.new(5),
      5,
      binary: true,
    )
    IMAP::Encoder.literal_prefix(binary, :sync).should eq({"~{5}\r\n", true})
    IMAP::Encoder.literal_prefix(binary, :plus).should eq({"~{5+}\r\n", false})
  end

  it "rejects CR, LF and NUL in atoms" do
    expect_raises(ArgumentError) { IMAP::Encoder.new.atom("FLAGS\r\nA2 LOGOUT") }
    expect_raises(ArgumentError) { IMAP::Encoder.new.atom("a\nb") }
    expect_raises(ArgumentError) { IMAP::Encoder.new.atom("") }
    expect_raises(ArgumentError) { IMAP::Encoder.new.flags(["\\Seen", "bad flag"]) }
    expect_raises(ArgumentError) { IMAP::Encoder.new.flags(["(x"]) }
  end

  it "encodes lists, flags, numbers and NIL" do
    text(&.atom("STORE").list { |e| e.atom("A").list(&.number(1)) }.nil_value).should eq("STORE (A (1)) NIL")
    text(&.flags([IMAP::Flags::SEEN, "$Forwarded"])).should eq("(\\Seen $Forwarded)")
    text(&.flags([] of String)).should eq("()")
  end

  it "encodes mailbox names" do
    text(&.mailbox("Entwürfe").mailbox("inbox").mailbox("Sent Items").mailbox("a&b"))
      .should eq(%(Entw&APw-rfe INBOX "Sent Items" a&-b))
    text(true, &.mailbox("Entwürfe")).should eq(%("Entwürfe"))
  end

  it "encodes dates" do
    time = Time.utc(2026, 12, 8, 10, 0, 0)
    text(&.date_time(time)).should eq(%("08-Dec-2026 10:00:00 +0000"))
    local = Time.local(
      2026,
      7,
      1,
      23,
      5,
      9,
      location: Time::Location.fixed(-7 * 3600),
    )
    text(&.date_time(local)).should eq(%("01-Jul-2026 23:05:09 -0700"))
    text(&.date(time)).should eq("8-Dec-2026")
  end

  it "encodes generic arguments" do
    parts = encode do |e|
      e.arg("OR").arg(["FROM", "John Doe"]).arg(IMAP::SequenceSet.new([1, 2, 3]))
      e.arg(IMAP::Atom.new("\\Seen")).arg(42).arg(nil).arg(Time.utc(2026, 1, 2)).arg("x".to_slice)
    end
    parts[0].should eq(%(OR (FROM "John Doe") 1:3 \\Seen 42 NIL 2-Jan-2026 ))
    parts[1].should eq(IMAP::Encoder::Literal.new("x".to_slice, 1))
  end
end

describe IMAP::SequenceSet do
  it "compacts arrays into ranges" do
    IMAP::SequenceSet.new([1, 2, 3, 7, 5, 6, 10, 3]).to_s.should eq("1:3,5:7,10")
    IMAP::SequenceSet.new([42]).to_s.should eq("42")
    IMAP::SequenceSet.new([4_u32, 2_u32]).to_s.should eq("2,4")
  end

  it "builds sets from numbers, ranges and strings" do
    IMAP::SequenceSet.new(5).to_s.should eq("5")
    IMAP::SequenceSet.new(1..10).to_s.should eq("1:10")
    IMAP::SequenceSet.new(1...10).to_s.should eq("1:9")
    IMAP::SequenceSet.new(3..3).to_s.should eq("3")
    IMAP::SequenceSet.new(5..).to_s.should eq("5:*")
    IMAP::SequenceSet.all.to_s.should eq("1:*")
    IMAP::SequenceSet.new("1,3:5,7:*").to_s.should eq("1,3:5,7:*")
    set = IMAP::SequenceSet.new(4)
    IMAP::SequenceSet.new(set).should eq(set)
  end

  it "rejects invalid sets" do
    expect_raises(ArgumentError) { IMAP::SequenceSet.new([] of Int32) }
    expect_raises(ArgumentError) { IMAP::SequenceSet.new([0, 1]) }
    expect_raises(ArgumentError) { IMAP::SequenceSet.new("1:3 UID") }
    expect_raises(ArgumentError) { IMAP::SequenceSet.new("1:2\r\n") }
    expect_raises(ArgumentError) { IMAP::SequenceSet.new(5..2) }
  end

  it "expands sets in order" do
    IMAP::SequenceSet.new("304,319:320").to_a.should eq([304, 319, 320])
    IMAP::SequenceSet.new("5:3").to_a.should eq([3, 4, 5])
    IMAP::SequenceSet.new("1:3,9").includes?(9).should be_true
    IMAP::SequenceSet.new("1:3,9").includes?(4).should be_false
    expect_raises(ArgumentError) { IMAP::SequenceSet.new("1:*").to_a }
  end
end
