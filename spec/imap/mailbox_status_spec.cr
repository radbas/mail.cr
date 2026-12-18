require "./imap_helper"

describe IMAP::MailboxStatus do
  it "builds the status of SELECT" do
    untagged = [
      "* 172 EXISTS", "* 1 RECENT", "* OK [UNSEEN 12] Message 12 is first unseen",
      "* OK [UIDVALIDITY 3857529045] UIDs valid", "* OK [UIDNEXT 4392] Predicted next UID",
      "* FLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft)",
      "* OK [PERMANENTFLAGS (\\Deleted \\Seen \\*)] Limited", "* OK [HIGHESTMODSEQ 715194045007] Highest",
    ].map { |line| parse_response(line + "\r\n").as(IMAP::Untagged) }
    tagged = parse_response("a1 OK [READ-ONLY] EXAMINE completed\r\n").as(IMAP::Tagged)
    status = IMAP::MailboxStatus.from_select(
      "INBOX",
      untagged,
      tagged,
    )
    status.exists.should eq(172)
    status.recent.should eq(1)
    status.first_unseen.should eq(12)
    status.uid_validity.should eq(3857529045)
    status.uid_next.should eq(4392)
    status.flags.size.should eq(5)
    status.permanent_flags.should eq(["\\Deleted", "\\Seen", "\\*"])
    status.highest_modseq.should eq(715194045007)
    status.read_only?.should be_true
    status.no_modseq?.should be_false
  end

  it "builds the status of STATUS" do
    response = parse_response("* STATUS INBOX (MESSAGES 231 UIDNEXT 44292 UNSEEN 3 UIDVALIDITY 9 HIGHESTMODSEQ 77 SIZE 1000)\r\n")
    status = IMAP::MailboxStatus.from_status("INBOX", response.as(IMAP::Untagged))
    {status.exists, status.uid_next, status.unseen, status.uid_validity, status.highest_modseq, status.size}
      .should eq({231, 44292, 3, 9, 77, 1000})
  end
end
