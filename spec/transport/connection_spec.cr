require "../support/foundation_helper"

include Radbas::Mail

private def pair
  a, b = UNIXSocket.pair
  {Transport::Connection.new(a), b}
end

describe Transport::Connection do
  it "reads CRLF and bare LF lines" do
    conn, peer = pair
    peer << "one\r\ntwo\nthree\r\n"
    peer.flush
    conn.read_line.should eq("one")
    conn.read_line.should eq("two")
    conn.read_line.should eq("three")
  end

  it "keeps 8-bit bytes in lines" do
    conn, peer = pair
    peer.write(Bytes[0x61, 0xE4, 0x0D, 0x0A])
    peer.flush
    conn.read_line.to_slice.should eq(Bytes[0x61, 0xE4])
  end

  it "raises ProtocolError on overlong lines" do
    conn, peer = pair
    conn.max_line_length = 4
    peer << "123456789\r\n"
    peer.flush
    expect_raises(ProtocolError) { conn.read_line }
    conn.closed?.should be_true
  end

  it "accepts a line of exactly max_line_length" do
    conn, peer = pair
    conn.max_line_length = 4
    peer << "1234\r\n"
    peer.flush
    conn.read_line.should eq("1234")
  end

  it "raises ConnectionError on EOF" do
    conn, peer = pair
    peer << "partial"
    peer.close
    expect_raises(ConnectionError, /EOF/) { conn.read_line }
    conn.closed?.should be_true
  end

  it "reads and copies exact byte counts" do
    conn, peer = pair
    peer << "abcdefgh"
    peer.flush
    String.new(conn.read_bytes(3)).should eq("abc")
    io = IO::Memory.new
    conn.copy_bytes(5, io)
    io.to_s.should eq("defgh")
  end

  it "raises ConnectionError on short reads" do
    conn, peer = pair
    peer << "ab"
    peer.close
    expect_raises(ConnectionError) { conn.read_bytes(3) }
  end

  it "raises ConnectionError on short copies" do
    conn, peer = pair
    peer << "ab"
    peer.close
    expect_raises(ConnectionError) { conn.copy_bytes(3, IO::Memory.new) }
  end

  it "writes strings, bytes and IOs" do
    conn, peer = pair
    conn.write("A1 LOGIN x y\r\n", sensitive: true)
    conn.write(Bytes[0x42, 0x0D, 0x0A])
    conn.write(IO::Memory.new("C\r\n"))
    conn.flush
    peer.gets("\r\n", chomp: true).should eq("A1 LOGIN x y")
    peer.gets("\r\n", chomp: true).should eq("B")
    peer.gets("\r\n", chomp: true).should eq("C")
  end

  it "raises ConnectionError after close" do
    conn, _peer = pair
    conn.close
    expect_raises(ConnectionError, /closed/) { conn.read_line }
  end

  it "maps connect failures to ConnectionError" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    server.close
    expect_raises(ConnectionError, /Cannot connect/) do
      Transport::Connection.open(
        "127.0.0.1",
        port,
        connect_timeout: 1.second,
      )
    end
  end
end
