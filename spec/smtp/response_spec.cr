require "./smtp_helper"

private def read_reply(*lines : String) : SMTP::Response
  a, b = UNIXSocket.pair
  lines.each { |line| b << line << "\r\n" }
  b.flush
  SMTP::Response.read(Transport::Connection.new(a))
end

describe SMTP::Response do
  it "reads a single-line reply" do
    response = read_reply("250 OK")
    response.code.should eq(250)
    response.lines.should eq(["OK"])
    response.enhanced_code.should be_nil
    response.success?.should be_true
  end

  it "reads a multi-line reply" do
    response = read_reply(
      "250-mail.example.com",
      "250-SIZE 100",
      "250 8BITMIME",
    )
    response.code.should eq(250)
    response.lines.should eq(["mail.example.com", "SIZE 100", "8BITMIME"])
    response.text.should eq("mail.example.com\nSIZE 100\n8BITMIME")
  end

  it "accepts a bare code and empty continuation lines" do
    read_reply("250-", "250").lines.should eq(["", ""])
    read_reply("334 ").lines.should eq([""])
  end

  it "detects the enhanced status code" do
    response = read_reply("550 5.1.1 User unknown")
    response.enhanced_code.should eq("5.1.1")
    response.lines.should eq(["5.1.1 User unknown"])
    read_reply("250 2.0.0").enhanced_code.should eq("2.0.0")
  end

  it "ignores an enhanced code of a different class" do
    read_reply("250 5.1.1 odd").enhanced_code.should be_nil
    read_reply("220 2.0.0.1 not a code").enhanced_code.should be_nil
  end

  it "classifies codes" do
    read_reply("354 go ahead").positive_intermediate?.should be_true
    read_reply("421 busy").transient_failure?.should be_true
    read_reply("554 no").permanent_failure?.should be_true
  end

  it "formats itself" do
    read_reply("550-first", "550 second").to_s.should eq("550 first\nsecond")
  end

  it "raises ProtocolError on garbage" do
    expect_raises(ProtocolError, /Malformed/) { read_reply("hello") }
    expect_raises(ProtocolError) { read_reply("25 short") }
    expect_raises(ProtocolError) { read_reply("250xOK") }
    expect_raises(ProtocolError) { read_reply("199 too low") }
  end

  it "raises ProtocolError when the codes of a multi-line reply differ" do
    expect_raises(ProtocolError, /changed/) { read_reply("250-a", "251 b") }
  end

  it "raises ConnectionError on EOF" do
    a, b = UNIXSocket.pair
    b << "250-partial\r\n"
    b.close
    expect_raises(ConnectionError) { SMTP::Response.read(Transport::Connection.new(a)) }
  end
end

describe SMTP::ResponseError do
  it "carries the response" do
    error = SMTP::ResponseError.new(SMTP::Response.new(550, ["5.1.1 User unknown"]))
    error.code.should eq(550)
    error.response.enhanced_code.should eq("5.1.1")
    error.message.should eq("SMTP error: 550 5.1.1 User unknown")
  end
end
