require "./imap_helper"

describe IMAP::FetchResult do
  it "decodes FETCH items" do
    response = parse_response("* 12 FETCH (UID 4827 FLAGS (\\Seen $Junk) INTERNALDATE \" 7-Jul-1996 02:44:25 -0700\" " \
                              "RFC822.SIZE 4286 MODSEQ (12121231000) ENVELOPE (NIL \"Hi\" NIL NIL NIL NIL NIL NIL NIL NIL) " \
                              "BODY[HEADER.FIELDS (SUBJECT)] {13}\r\nSubject: Hi\r\n BODY[1] \"text\" BODY[]<0> {3}\r\nabc " \
                              "BINARY[2] NIL BODYSTRUCTURE (\"text\" \"plain\" NIL NIL NIL \"7bit\" 4 1))\r\n")
    result = IMAP::FetchResult.from(response.as(IMAP::Untagged))
    result.seq.should eq(12)
    result.uid.should eq(4827)
    result.flags.should eq(["\\Seen", "$Junk"])
    result.internal_date.should eq(Time.utc(1996, 7, 7, 9, 44, 25))
    result.size.should eq(4286)
    result.modseq.should eq(12121231000)
    result.envelope.should_not(be_nil).subject.should eq("Hi")
    result.body_structure.should_not(be_nil).mime_type.should eq("text/plain")
    String.new(result.sections["BODY[HEADER.FIELDS (SUBJECT)]"]).should eq("Subject: Hi\r\n")
    String.new(result.section("1").should_not(be_nil)).should eq("text")
    String.new(result.sections["BODY[]<0>"]).should eq("abc")
    result.section("2").should be_nil
    result.items["BINARY[2]"]?.should be_nil
  end
end
