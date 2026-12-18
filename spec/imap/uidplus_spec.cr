require "./imap_helper"

describe "UIDPLUS data" do
  it "parses COPYUID and APPENDUID" do
    code = parse_response("a1 OK [COPYUID 38505 304,319:320 3956:3958] Done\r\n").as(IMAP::Tagged).code
    expected = IMAP::CopyUID.new(
      38505,
      [304_u32, 319_u32, 320_u32],
      [3956_u32, 3957_u32, 3958_u32],
    )
    IMAP::CopyUID.from(code).should eq(expected)
    code = parse_response("a1 OK [APPENDUID 38505 3955] Done\r\n").as(IMAP::Tagged).code
    IMAP::AppendUID.from(code).should eq(IMAP::AppendUID.new(38505, 3955))
    IMAP::AppendUID.from(nil).should be_nil
    IMAP::CopyUID.from(IMAP::ResponseCode.new("COPYUID", ["x"] of IMAP::Value)).should be_nil
  end
end
