require "./imap_helper"

describe IMAP::Event do
  it "turns responses into events" do
    event = ->(line : String) { IMAP::Event.from(parse_response(line + "\r\n")) }
    event.call("* 5 EXISTS").as(IMAP::Event::Exists).count.should eq(5)
    event.call("* 3 EXPUNGE").as(IMAP::Event::Expunge).seq.should eq(3)
    vanished = event.call("* VANISHED (EARLIER) 41,43:45").as(IMAP::Event::Vanished)
    vanished.earlier?.should be_true
    vanished.uids.to_a.should eq([41, 43, 44, 45])
    event.call("* VANISHED 7").as(IMAP::Event::Vanished).earlier?.should be_false
    flags = event.call("* 4 FETCH (UID 9 FLAGS (\\Seen) MODSEQ (77))").as(IMAP::Event::FlagsChanged)
    {flags.seq, flags.uid, flags.flags, flags.modseq}.should eq({4, 9, ["\\Seen"], 77})
    event.call("* 4 FETCH (UID 9)").should be_nil
    event.call("* OK [ALERT] Maintenance").as(IMAP::Event::Alert).text.should eq("Maintenance")
    event.call("a1 NO [ALERT] Password expired").as(IMAP::Event::Alert).text.should eq("Password expired")
    event.call("* BYE Shutting down").as(IMAP::Event::Bye).text.should eq("Shutting down")
    event.call("* OK Still here").should be_nil
    event.call("* FLAGS (\\Seen)").should be_nil
  end
end
