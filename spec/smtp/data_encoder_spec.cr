require "./smtp_helper"

# Encodes `input` fed in chunks of `chunk_size` bytes.
private def encode(input : String, chunk_size : Int32) : String
  io = IO::Memory.new
  encoder = SMTP::DataEncoder.new(io)
  input.to_slice.each_slice(chunk_size) { |chunk| encoder.write(Bytes.new(chunk.to_unsafe, chunk.size)) }
  encoder.finish
  io.to_s
end

private CASES = {
  ""                         => ".\r\n",
  "a"                        => "a\r\n.\r\n",
  "a\r\n"                    => "a\r\n.\r\n",
  "a\r\nb\r\n"               => "a\r\nb\r\n.\r\n",
  ".a\r\n"                   => "..a\r\n.\r\n",
  "a\r\n.\r\nb"              => "a\r\n..\r\nb\r\n.\r\n",
  "a\r\n..b\r\n"             => "a\r\n...b\r\n.\r\n",
  "a.b\r\n.\r\n"             => "a.b\r\n..\r\n.\r\n",
  "a\nb\n"                   => "a\r\nb\r\n.\r\n",
  "a\n.b"                    => "a\r\n..b\r\n.\r\n",
  "a\rb\r"                   => "a\r\nb\r\n.\r\n",
  "a\r\r\nb"                 => "a\r\n\r\nb\r\n.\r\n",
  "a\r.b"                    => "a\r\n..b\r\n.\r\n",
  "\n\n"                     => "\r\n\r\n.\r\n",
  "\r"                       => "\r\n.\r\n",
  "Subject: hi\r\n\r\n.\r\n" => "Subject: hi\r\n\r\n..\r\n.\r\n",
}

describe SMTP::DataEncoder do
  CASES.each do |input, expected|
    it "encodes #{input.inspect}" do
      (1..4).each { |size| encode(input, size).should eq(expected) }
      encode(input, 1024).should eq(expected)
    end
  end

  it "passes 8-bit bytes through" do
    encode("Grüße\n", 1).should eq("Grüße\r\n.\r\n")
  end

  it "handles a dot after CR LF split across chunks" do
    io = IO::Memory.new
    encoder = SMTP::DataEncoder.new(io)
    encoder.write("a\r".to_slice)
    encoder.write("\n".to_slice)
    encoder.write(".".to_slice)
    encoder.write("b\r".to_slice)
    encoder.finish
    io.to_s.should eq("a\r\n..b\r\n.\r\n")
  end
end
