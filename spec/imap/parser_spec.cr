require "./imap_helper"

private def untagged(data : String) : IMAP::Untagged
  parse_response(data).as(IMAP::Untagged)
end

private def tagged(data : String) : IMAP::Tagged
  parse_response(data).as(IMAP::Tagged)
end

private def fetch_items(data : String) : Array(IMAP::Value)
  untagged(data).data[0].as(Array(IMAP::Value))
end

describe IMAP::Parser do
  describe "tagged responses" do
    it "parses status, code and text" do
      response = tagged("a003 OK [READ-WRITE] SELECT completed\r\n")
      response.tag.should eq("a003")
      response.status.should eq(IMAP::Status::OK)
      response.ok?.should be_true
      response.code.should_not(be_nil).name.should eq("READ-WRITE")
      response.text.should eq("SELECT completed")
    end

    it "parses NO and BAD" do
      tagged("a1 NO [TRYCREATE] Mailbox does not exist\r\n").status.should eq(IMAP::Status::NO)
      tagged("a1 NO [TRYCREATE] x\r\n").code.should_not(be_nil).name.should eq("TRYCREATE")
      tagged("a2 bad Command unknown\r\n").status.should eq(IMAP::Status::BAD)
    end

    it "accepts a missing text" do
      response = tagged("a1 OK\r\n")
      response.text.should eq("")
      response.code.should be_nil
    end

    it "parses structured response codes" do
      tagged("a1 OK [APPENDUID 38505 3955] APPEND completed\r\n").code.should_not(be_nil).data.should eq(["38505", "3955"])
      code = tagged("a1 OK [COPYUID 38505 304,319:320 3956:3958] Done\r\n").code.should_not(be_nil)
      code.name.should eq("COPYUID")
      code.data.should eq(["38505", "304,319:320", "3956:3958"])
      code = tagged("a1 OK [CAPABILITY IMAP4rev1 IDLE AUTH=PLAIN] Logged in\r\n").code.should_not(be_nil)
      code.data.should eq(["IMAP4rev1", "IDLE", "AUTH=PLAIN"])
      tagged("a1 OK [MODIFIED 7,9] Conditional STORE failed\r\n").code.should_not(be_nil).data.should eq(["7,9"])
    end

    it "keeps the raw text of unknown codes" do
      code = tagged("a1 NO [WEBALERT https://example.com/x?a=(b] Please log in\r\n").code.should_not(be_nil)
      code.name.should eq("WEBALERT")
      code.data.should eq(["https://example.com/x?a=(b"])
    end
  end

  describe "untagged responses" do
    it "parses numeric responses" do
      response = untagged("* 23 EXISTS\r\n")
      response.name.should eq("EXISTS")
      response.number.should eq(23)
      untagged("* 5 RECENT\r\n").number.should eq(5)
      untagged("* 44 expunge\r\n").name.should eq("EXPUNGE")
    end

    it "parses status responses with codes" do
      response = untagged("* OK [UNSEEN 17] Message 17 is the first unseen message\r\n")
      response.name.should eq("OK")
      response.code.should_not(be_nil).number.should eq(17)
      response.text.should eq("Message 17 is the first unseen message")
      untagged("* OK [UIDVALIDITY 3857529045] UIDs valid\r\n").code.should_not(be_nil).number.should eq(3857529045)
      untagged("* OK [HIGHESTMODSEQ 715194045007]\r\n").code.should_not(be_nil).number.should eq(715194045007)
      untagged("* OK [NOMODSEQ] Sorry\r\n").code.should_not(be_nil).name.should eq("NOMODSEQ")
      untagged("* OK [CLOSED] Previous mailbox closed\r\n").code.should_not(be_nil).name.should eq("CLOSED")
      untagged("* OK [PERMANENTFLAGS (\\Deleted \\Seen \\*)] Limited\r\n").code.should_not(be_nil).data
        .should eq([["\\Deleted", "\\Seen", "\\*"]])
      untagged("* BYE Autologout; idle for too long\r\n").text.should eq("Autologout; idle for too long")
      untagged("* PREAUTH IMAP4rev1 server ready\r\n").name.should eq("PREAUTH")
      untagged("* OK [ALERT] System shutdown in 10 minutes\r\n").code.should_not(be_nil).name.should eq("ALERT")
    end

    it "parses data responses" do
      untagged("* CAPABILITY IMAP4rev1 STARTTLS AUTH=GSSAPI LOGINDISABLED\r\n").data
        .should eq(["IMAP4rev1", "STARTTLS", "AUTH=GSSAPI", "LOGINDISABLED"])
      untagged("* FLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft)\r\n").data
        .should eq([["\\Answered", "\\Flagged", "\\Deleted", "\\Seen", "\\Draft"]])
      untagged("* LIST (\\Noselect) \"/\" ~/Mail/foo\r\n").data.should eq([["\\Noselect"], "/", "~/Mail/foo"])
      untagged("* LIST () NIL INBOX\r\n").data.should eq([[] of IMAP::Value, nil, "INBOX"])
      untagged("* LIST (\\HasNoChildren \\Drafts) \"/\" [Gmail]/Drafts\r\n").data[2].should eq("[Gmail]/Drafts")
      untagged("* STATUS blurdybloop (MESSAGES 231 UIDNEXT 44292)\r\n").data
        .should eq(["blurdybloop", ["MESSAGES", "231", "UIDNEXT", "44292"]])
      untagged("* SEARCH 2 84 882\r\n").data.should eq(["2", "84", "882"])
      untagged("* SEARCH\r\n").data.should be_empty
      untagged("* SEARCH 2 5 (MODSEQ 917162500)\r\n").data.should eq(["2", "5", ["MODSEQ", "917162500"]])
      untagged("* VANISHED (EARLIER) 41,43:116\r\n").data.should eq([["EARLIER"], "41,43:116"])
      untagged("* NAMESPACE ((\"\" \"/\")) NIL ((\"Shared/\" \"/\"))\r\n").data
        .should eq([[["", "/"]], nil, [["Shared/", "/"]]])
      untagged("* ID (\"name\" \"Dovecot\" \"support-url\" NIL)\r\n").data
        .should eq([["name", "Dovecot", "support-url", nil]])
    end

    it "parses quoted strings with escapes, NIL and 8-bit data" do
      untagged(%(* X "a \\"b\\" \\\\c" NIL "NIL" "" "Grüße"\r\n)).data
        .should eq([%(a "b" \\c), nil, "NIL", "", "Grüße"])
    end

    it "parses literals, including several per response" do
      untagged("* LIST () \"/\" {9}\r\nSent Mail\r\n").data[2].should eq("Sent Mail")
      items = fetch_items("* 12 FETCH (BODY[HEADER] {14}\r\nSubject: x\r\n\r\n UID 7 BODY[TEXT] {5}\r\nhello FLAGS (\\Seen))\r\n")
      items.should eq(["BODY[HEADER]", "Subject: x\r\n\r\n", "UID", "7", "BODY[TEXT]", "hello", "FLAGS", ["\\Seen"]])
    end

    it "parses binary literals" do
      fetch_items("* 1 FETCH (BINARY[1] ~{3}\r\na\u0000b)\r\n").should eq(["BINARY[1]", "a\u0000b"])
    end

    it "parses section specs as FETCH item names" do
      items = fetch_items("* 1 FETCH (UID 3 BODY[HEADER.FIELDS (DATE FROM)]<0> {5}\r\nDate:)\r\n")
      items.should eq(["UID", "3", "BODY[HEADER.FIELDS (DATE FROM)]<0>", "Date:"])
      fetch_items("* 1 FETCH (body[1.2] NIL)\r\n").should eq(["BODY[1.2]", nil])
    end

    it "parses the RFC 3501 FETCH example" do
      items = fetch_items(<<-'RESPONSE'.gsub("\n", "") + "\r\n")
        * 12 FETCH (FLAGS (\Seen) INTERNALDATE "17-Jul-1996 02:44:25 -0700" RFC822.SIZE 4286
         ENVELOPE ("Wed, 17 Jul 1996 02:23:25 -0700 (PDT)" "IMAP4rev1 WG mtg summary and minutes"
         (("Terry Gray" NIL "gray" "cac.washington.edu")) (("Terry Gray" NIL "gray" "cac.washington.edu"))
         (("Terry Gray" NIL "gray" "cac.washington.edu")) ((NIL NIL "imap" "cac.washington.edu"))
         ((NIL NIL "minutes" "CNRI.Reston.VA.US")("John Klensin" NIL "KLENSIN" "MIT.EDU")) NIL NIL
         "<B27397-0100000@cac.washington.edu>") BODY ("TEXT" "PLAIN" ("CHARSET" "US-ASCII") NIL NIL "7BIT" 3028 92))
        RESPONSE
      items.size.should eq(10)
      items[0].should eq("FLAGS")
      items[5].should eq("4286")
      envelope = items[7].as(Array(IMAP::Value))
      envelope[1].should eq("IMAP4rev1 WG mtg summary and minutes")
      envelope[6].as(Array(IMAP::Value)).size.should eq(2)
    end

    it "parses multipart lists without separating spaces" do
      fetch_items(%(* 1 FETCH (BODYSTRUCTURE (("text" "plain")("text" "html") "alternative"))\r\n))
        .should eq(["BODYSTRUCTURE", [["text", "plain"], ["text", "html"], "alternative"]])
    end
  end

  describe "continuations" do
    it "parses text and empty continuations" do
      parse_response("+ Ready for literal data\r\n").as(IMAP::Continuation).text.should eq("Ready for literal data")
      parse_response("+\r\n").as(IMAP::Continuation).text.should eq("")
      parse_response("+ dGVzdA==\r\n").as(IMAP::Continuation).text.should eq("dGVzdA==")
    end
  end

  describe "streaming" do
    it "writes the sink's FETCH item to the IO" do
      a, b = UNIXSocket.pair
      b << "* 1 FETCH (UID 9 BODY[1]<100> {11}\r\nhello world FLAGS ())\r\n* 2 FETCH (BODY[1] \"quoted\")\r\n"
      b.flush
      parser = IMAP::Parser.new(Transport::Connection.new(a))
      io = IO::Memory.new
      parser.sink = sink = IMAP::Parser::Sink.new("body[1]", io)
      parser.read.as(IMAP::Untagged).data[0].should eq(["UID", "9", "BODY[1]<100>", "", "FLAGS", [] of IMAP::Value])
      parser.read
      io.to_s.should eq("hello worldquoted")
      sink.written.should eq(17)
      sink.found?.should be_true
    end
  end

  describe "protocol violations" do
    [
      "\r\n",
      "garbage\r\n",
      "a1 MAYBE fine\r\n",
      "* 5 FETCH (FLAGS (\\Seen)\r\n",
      "* 5 FETCH FLAGS\r\n",
      "* X \"unterminated\r\n",
      "* X (a b\r\n",
      "* X a)\r\n",
      "* X {5} trailing\r\n",
      "* X {abc}\r\n",
      "* 99999999999 EXISTS\r\n",
      "*  5 EXISTS\r\n",
      "a1 OK [ALERT text\r\n",
      "* X BODY[1\r\n",
    ].each do |data|
      it "rejects #{data.inspect}" do
        expect_raises(ProtocolError) { parse_response(data) }
      end
    end

    it "raises ConnectionError on EOF inside a literal" do
      a, b = UNIXSocket.pair
      b << "* 1 FETCH (BODY[] {100}\r\nshort"
      b.close
      expect_raises(ConnectionError) { IMAP::Parser.new(Transport::Connection.new(a)).read }
    end
  end
end
