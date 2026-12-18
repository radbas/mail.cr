require "./imap_helper"

describe IMAP::Mailbox do
  it "parses LIST responses with SPECIAL-USE" do
    response = parse_response(%(* LIST (\\HasNoChildren \\Sent) "/" "Gesendete Objekte"\r\n)).as(IMAP::Untagged)
    mailbox = IMAP::Mailbox.from(response)
    mailbox.name.should eq("Gesendete Objekte")
    mailbox.delimiter.should eq("/")
    mailbox.special_use.should eq(IMAP::SpecialUse::Sent)
    mailbox.selectable?.should be_true
    mailbox.inbox?.should be_false

    response = parse_response(%(* LIST (\\Noselect \\HasChildren) "." "Entw&APw-rfe"\r\n)).as(IMAP::Untagged)
    mailbox = IMAP::Mailbox.from(response)
    mailbox.name.should eq("Entwürfe")
    mailbox.special_use.should be_nil
    mailbox.selectable?.should be_false
    mailbox.attribute?("\\haschildren").should be_true
    IMAP::Mailbox.from(response, utf8: true).name.should eq("Entw&APw-rfe")

    ["\\All", "\\Archive", "\\Drafts", "\\Flagged", "\\Junk", "\\Trash"].each do |attribute|
      response = parse_response(%(* LIST (#{attribute}) "/" x\r\n)).as(IMAP::Untagged)
      IMAP::Mailbox.from(response).special_use.to_s.should eq(attribute[1..])
    end
  end
end
