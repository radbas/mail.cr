require "./imap_helper"

CAPS = "IMAP4rev1 SASL-IR LITERAL+ ID ENABLE IDLE MOVE UIDPLUS CONDSTORE QRESYNC NAMESPACE SPECIAL-USE AUTH=PLAIN"

# Starts a client on a fake server that sent a greeting with the given capabilities.
# A failing script closes the server socket, so the client cannot hang.
private def session(caps : String? = CAPS, &script : FakeServer ->) : {FakeServer, IMAP::Client}
  server = FakeServer.new
  server.script do |fake|
    fake.send(caps ? "* OK [CAPABILITY #{caps}] Dovecot ready." : "* OK ready")
    begin
      script.call(fake)
    rescue ex
      fake.close
      raise ex
    end
  end
  {server, IMAP::Client.new(server.connection)}
end

private def finish(server : FakeServer, client : IMAP::Client) : Nil
  server.finish
  client.close
end

# Waits until the condition holds, failing after the timeout.
private def wait_until(timeout : Time::Span = 3.seconds, & : -> Bool) : Nil
  deadline = Time.instant + timeout
  until yield
    raise "Condition not met within #{timeout}" if Time.instant > deadline
    sleep 1.millisecond
  end
end

# Runs the block in a fiber and fails if it does not finish in time.
private def within(timeout : Time::Span = 3.seconds, &block : ->) : Nil
  done = Channel(Exception?).new(1)
  spawn do
    block.call
    done.send(nil)
  rescue ex
    done.send(ex)
  end
  select
  when ex = done.receive
    raise ex if ex
  when timeout(timeout)
    raise "Block did not finish within #{timeout}"
  end
end

describe IMAP::Client do
  describe "session" do
    it "type checks the network constructors" do
      typeof(IMAP::Client.open("imap.example.com", tls: :start_tls)).should eq(IMAP::Client)
      capabilities = typeof(
        IMAP::Client.open(
          "imap.example.com",
          993,
          read_timeout: nil,
          &.capabilities
        )
      )
      capabilities.should eq(Array(String))
    end

    it "uses the capabilities of the greeting" do
      server, client = session { }
      client.greeting.name.should eq("OK")
      client.capabilities.should contain("IDLE")
      client.capable?("literal+").should be_true
      client.capable?("STARTTLS").should be_false
      finish(server, client)
    end

    it "asks for capabilities if the greeting has none" do
      server, client = session(nil) do |fake|
        fake.expect "a1 CAPABILITY"
        fake.send "* CAPABILITY IMAP4rev1 IDLE"
        fake.send "a1 OK done"
      end
      client.capabilities.should eq(["IMAP4REV1", "IDLE"])
      client.capabilities.should eq(["IMAP4REV1", "IDLE"])
      finish(server, client)
    end

    it "accepts PREAUTH and rejects BYE and garbage greetings" do
      server = FakeServer.new
      server.script(&.send("* PREAUTH [CAPABILITY IMAP4rev1] Welcome"))
      client = IMAP::Client.new(server.connection)
      client.greeting.name.should eq("PREAUTH")
      finish(server, client)

      server = FakeServer.new
      server.script(&.send("* BYE Too many connections"))
      expect_raises(ConnectionError, /Too many connections/) { IMAP::Client.new(server.connection) }
      server.connection.closed?.should be_true

      server = FakeServer.new
      server.script(&.send("a1 OK hello"))
      expect_raises(ProtocolError) { IMAP::Client.new(server.connection) }
    end

    it "logs in and refreshes capabilities" do
      server, client = session do |fake|
        fake.expect "a1 LOGIN john@example.com \"pa ss\""
        fake.send "a1 OK [CAPABILITY IMAP4rev1 IDLE MOVE] Logged in"
      end
      client.login("john@example.com", "pa ss")
      client.capabilities.should eq(["IMAP4REV1", "IDLE", "MOVE"])
      finish(server, client)
    end

    it "re-reads capabilities after a login without CAPABILITY code" do
      server, client = session do |fake|
        fake.expect "a1 LOGIN john secret"
        fake.send "a1 OK Logged in"
        fake.expect "a2 CAPABILITY"
        fake.send "* CAPABILITY IMAP4rev1 X-AFTER"
        fake.send "a2 OK done"
      end
      client.login("john", "secret")
      client.capable?("X-AFTER").should be_true
      finish(server, client)
    end

    it "raises AuthenticationError on a failed login and stays usable" do
      server, client = session do |fake|
        fake.expect "a1 LOGIN john wrong"
        fake.send "a1 NO [AUTHENTICATIONFAILED] Authentication failed."
        fake.expect "a2 NOOP"
        fake.send "a2 OK done"
      end
      expect_raises(AuthenticationError, /Authentication failed/) { client.login("john", "wrong") }
      client.noop
      finish(server, client)
    end

    it "honors LOGINDISABLED" do
      server, client = session("IMAP4rev1 STARTTLS LOGINDISABLED") { }
      expect_raises(AuthenticationError, /LOGINDISABLED/) { client.login("john", "secret") }
      finish(server, client)
    end

    it "authenticates with SASL-IR" do
      initial = Base64.strict_encode("\0john@example.com\0secret")
      server, client = session do |fake|
        fake.expect "a1 AUTHENTICATE PLAIN #{initial}"
        fake.send "a1 OK [CAPABILITY IMAP4rev1 X-AUTHED] Logged in"
      end
      client.authenticate(SASL::Plain.new("john@example.com", "secret"))
      client.capable?("X-AUTHED").should be_true
      finish(server, client)
    end

    it "authenticates with continuations" do
      server, client = session("IMAP4rev1 AUTH=PLAIN AUTH=LOGIN") do |fake|
        fake.expect "a1 AUTHENTICATE PLAIN"
        fake.send "+ "
        fake.expect Base64.strict_encode("\0john\0secret")
        fake.send "a1 OK Logged in"
        fake.expect "a2 AUTHENTICATE LOGIN"
        fake.send "+ #{Base64.strict_encode("Username:")}"
        fake.expect Base64.strict_encode("john")
        fake.send "+ #{Base64.strict_encode("Password:")}"
        fake.expect Base64.strict_encode("secret")
        fake.send "a2 OK Logged in"
      end
      client.authenticate(SASL::Plain.new("john", "secret"))
      client.authenticate(SASL::Login.new("john", "secret"))
      finish(server, client)
    end

    it "raises AuthenticationError when AUTHENTICATE fails" do
      server, client = session do |fake|
        fake.expect /\Aa1 AUTHENTICATE XOAUTH2 /
        fake.send "+ #{Base64.strict_encode(%({"status":"401"}))}"
        fake.expect ""
        fake.send "a1 NO [AUTHENTICATIONFAILED] Invalid credentials"
      end
      expect_raises(AuthenticationError, /Invalid credentials/) do
        client.authenticate(SASL::XOAuth2.new("john@example.com", "token"))
      end
      finish(server, client)
    end

    it "performs STARTTLS before starting the session" do
      server = FakeServer.new
      server.script do |fake|
        fake.send "* OK [CAPABILITY IMAP4rev1 STARTTLS LOGINDISABLED] ready"
        fake.expect "a1 STARTTLS"
        fake.send "a1 OK Begin TLS negotiation now"
        fake.close # no TLS on this side: the handshake fails
      end
      expect_raises(ConnectionError) { IMAP::Client.new(server.connection, starttls: true) }
      server.finish
      server.connection.closed?.should be_true
    end

    it "refuses to continue without STARTTLS" do
      server = FakeServer.new
      server.script do |fake|
        fake.send "* OK ready"
        fake.expect "a1 CAPABILITY"
        fake.send "* CAPABILITY IMAP4rev1 AUTH=PLAIN"
        fake.send "a1 OK done"
      end
      expect_raises(ConnectionError, /STARTTLS/) { IMAP::Client.new(server.connection, starttls: true) }
      server.finish
      server.connection.closed?.should be_true
    end

    it "sends ENABLE, ID and NAMESPACE" do
      server, client = session do |fake|
        fake.expect "a1 ENABLE CONDSTORE UTF8=ACCEPT"
        fake.send "* ENABLED CONDSTORE UTF8=ACCEPT"
        fake.send "a1 OK Enabled"
        fake.expect %(a2 ID ("name" "radbas-mail" "version" "1.0"))
        fake.send %(* ID ("name" "Dovecot" "support-url" NIL))
        fake.send "a2 OK ID completed"
        fake.expect "a3 ID NIL"
        fake.send "* ID NIL"
        fake.send "a3 OK ID completed"
        fake.expect "a4 NAMESPACE"
        fake.send %(* NAMESPACE (("" "/")) NIL NIL)
        fake.send "a4 OK done"
        fake.expect %(a5 CREATE "Entwürfe")
        fake.send "a5 OK created"
      end
      client.enable("CONDSTORE", "UTF8=ACCEPT").should eq(["CONDSTORE", "UTF8=ACCEPT"])
      client.enabled.should eq(Set{"CONDSTORE", "UTF8=ACCEPT"})
      client.id(name: "radbas-mail", version: "1.0").should eq({"name" => "Dovecot", "support-url" => nil})
      client.id.should be_empty
      client.namespace.personal.should eq([IMAP::Namespace.new("", "/")])
      client.create("Entwürfe")
      finish(server, client)
    end

    it "logs out and reports a clean disconnect" do
      events = [] of IMAP::Event
      server, client = session do |fake|
        fake.expect "a1 LOGOUT"
        fake.send "* BYE Logging out"
        fake.send "a1 OK Logout completed."
        fake.close
      end
      client.on_event { |event| events << event }
      client.logout
      server.finish
      client.closed?.should be_true
      events.map(&.class).should eq([IMAP::Event::Bye, IMAP::Event::Disconnected])
      events.last.as(IMAP::Event::Disconnected).error.should be_nil
      expect_raises(ConnectionError) { client.noop }
      client.logout # no-op when closed
    end
  end

  describe "mailboxes" do
    it "lists mailboxes with SPECIAL-USE attributes" do
      server, client = session do |fake|
        fake.expect %(a1 LIST "" "*")
        fake.send %(* LIST (\\HasNoChildren) "/" INBOX)
        fake.send %(* LIST (\\HasNoChildren \\Sent) "/" "Sent Items")
        fake.send %(* LIST (\\HasNoChildren \\Drafts) "/" "Entw&APw-rfe")
        fake.send %(* LIST (\\Noselect \\HasChildren) "/" {7}\r\n[Gmail])
        fake.send "a1 OK List completed."
        fake.expect %(a2 LIST "" "Entw&APw-rfe/%")
        fake.send "a2 OK done"
      end
      mailboxes = client.list
      mailboxes.map(&.name).should eq(["INBOX", "Sent Items", "Entwürfe", "[Gmail]"])
      mailboxes.map(&.special_use).should eq([nil, IMAP::SpecialUse::Sent, IMAP::SpecialUse::Drafts, nil])
      mailboxes.last.selectable?.should be_false
      client.list("", "Entwürfe/%").should be_empty
      finish(server, client)
    end

    it "selects with CONDSTORE" do
      server, client = session do |fake|
        fake.expect "a1 SELECT INBOX (CONDSTORE)"
        fake.send "* FLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft)"
        fake.send "* OK [PERMANENTFLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft \\*)] Flags permitted."
        fake.send "* 172 EXISTS"
        fake.send "* 0 RECENT"
        fake.send "* OK [UIDVALIDITY 3857529045] UIDs valid"
        fake.send "* OK [UIDNEXT 4392] Predicted next UID"
        fake.send "* OK [HIGHESTMODSEQ 715194045007] Highest"
        fake.send "a1 OK [READ-WRITE] Select completed (0.001 + 0.000 secs)."
      end
      status = client.select("INBOX", condstore: true)
      status.name.should eq("INBOX")
      status.exists.should eq(172)
      status.uid_validity.should eq(3857529045)
      status.uid_next.should eq(4392)
      status.highest_modseq.should eq(715194045007)
      status.read_only?.should be_false
      finish(server, client)
    end

    it "selects with QRESYNC, enabling it first, and reports changes as events" do
      events = [] of IMAP::Event
      server, client = session do |fake|
        fake.expect "a1 ENABLE QRESYNC"
        fake.send "* ENABLED QRESYNC"
        fake.send "a1 OK Enabled"
        fake.expect "a2 EXAMINE Archive (QRESYNC (67890007 20050715194045000 41:211,214))"
        fake.send "* 314 EXISTS"
        fake.send "* OK [UIDVALIDITY 67890007] Ok"
        fake.send "* OK [HIGHESTMODSEQ 20050715194045000] Ok"
        fake.send "* VANISHED (EARLIER) 41,43:116,118"
        fake.send "* 49 FETCH (UID 117 FLAGS (\\Seen \\Answered) MODSEQ (90060115194045001))"
        fake.send "a2 OK [READ-ONLY] Examine completed"
      end
      client.on_event { |event| events << event }
      qresync = IMAP::QResync.new(
        67890007,
        20050715194045000,
        IMAP::SequenceSet.new("41:211,214"),
      )
      status = client.examine("Archive", qresync: qresync)
      status.read_only?.should be_true
      status.exists.should eq(314)
      vanished = events.compact_map(&.as?(IMAP::Event::Vanished)).first
      vanished.earlier?.should be_true
      vanished.uids.to_a.size.should eq(76)
      flags = events.compact_map(&.as?(IMAP::Event::FlagsChanged)).first
      {flags.seq, flags.uid, flags.flags, flags.modseq}.should eq({49, 117, ["\\Seen", "\\Answered"], 90060115194045001})
      finish(server, client)
    end

    it "gets STATUS and manages mailboxes" do
      server, client = session do |fake|
        fake.expect "a1 STATUS Drafts (MESSAGES UIDNEXT UIDVALIDITY UNSEEN)"
        fake.send "* STATUS Drafts (MESSAGES 3 UIDNEXT 10 UIDVALIDITY 5 UNSEEN 1)"
        fake.send "a1 OK done"
        fake.expect %(a2 RENAME "Old Name" Archive/2026)
        fake.send "a2 OK done"
        fake.expect "a3 DELETE Junk"
        fake.send "a3 OK done"
        fake.expect "a4 SUBSCRIBE Archive/2026"
        fake.send "a4 OK done"
        fake.expect "a5 UNSUBSCRIBE Archive/2026"
        fake.send "a5 OK done"
        fake.expect "a6 UNSELECT"
        fake.send "a6 OK done"
        fake.expect "a7 CLOSE"
        fake.send "a7 OK done"
      end
      status = client.status("Drafts")
      {status.exists, status.uid_next, status.uid_validity, status.unseen}.should eq({3, 10, 5, 1})
      client.rename("Old Name", "Archive/2026")
      client.delete("Junk")
      client.subscribe("Archive/2026")
      client.unsubscribe("Archive/2026")
      client.unselect
      client.close_mailbox
      finish(server, client)
    end
  end

  describe "messages" do
    it "searches by UID" do
      server, client = session do |fake|
        fake.expect "a1 UID SEARCH UNSEEN SINCE 1-Dec-2026"
        fake.send "* SEARCH 3 7 12"
        fake.send "a1 OK done"
        fake.expect %(a2 UID SEARCH FROM "John Doe" SINCE 8-Dec-2026 UID 1:5)
        fake.send "* SEARCH"
        fake.send "a2 OK done"
        fake.expect "a3 UID SEARCH CHARSET UTF-8 OR (SUBJECT {7+}"
        fake.read_bytes(7).should eq("Grüße")
        fake.expect ") (TO john@example.com) MODSEQ 5"
        fake.send "* SEARCH 4 (MODSEQ 917162500)"
        fake.send "a3 OK done"
      end
      client.uid_search("UNSEEN SINCE 1-Dec-2026").should eq([3, 7, 12])
      client.uid_search(["FROM", "John Doe", "SINCE", Time.utc(2026, 12, 8), "UID", IMAP::SequenceSet.new(1..5)]).should be_empty
      criteria = ["OR", ["SUBJECT", "Grüße"], ["TO", "john@example.com"], "MODSEQ", 5]
      client.uid_search(criteria).should eq([4])
      finish(server, client)
    end

    it "fetches by UID with literals, merging split responses" do
      server, client = session do |fake|
        fake.expect "a1 UID FETCH 1:* (UID FLAGS RFC822.SIZE BODY.PEEK[HEADER.FIELDS (SUBJECT)]) (CHANGEDSINCE 12345)"
        fake.send "* 1 FETCH (UID 41 FLAGS (\\Seen) RFC822.SIZE 900 BODY[HEADER.FIELDS (SUBJECT)] {14}\r\n" \
                  "Subject: A\r\n\r\n MODSEQ (12346))"
        fake.send "* 2 FETCH (UID 42 BODY[HEADER.FIELDS (SUBJECT)] \"\")"
        fake.send "* 5 FETCH (FLAGS (\\Deleted))"
        fake.send "* 2 FETCH (UID 42 FLAGS ())"
        fake.send "a1 OK Fetch completed."
        fake.expect "a2 FETCH 2 FLAGS"
        fake.send "* 2 FETCH (FLAGS ())"
        fake.send "a2 OK done"
      end
      items = ["UID", "FLAGS", "RFC822.SIZE", "BODY.PEEK[HEADER.FIELDS (SUBJECT)]"]
      results = client.uid_fetch(
        IMAP::SequenceSet.all,
        items,
        changed_since: 12345_u64,
      )
      results.map(&.uid).should eq([41, 42])
      results[0].flags.should eq(["\\Seen"])
      results[0].size.should eq(900)
      results[0].modseq.should eq(12346)
      String.new(results[0].sections["BODY[HEADER.FIELDS (SUBJECT)]"]).should eq("Subject: A\r\n\r\n")
      results[1].flags.should eq([] of String)
      results[1].sections["BODY[HEADER.FIELDS (SUBJECT)]"].should be_empty
      client.fetch(2, "FLAGS").map(&.seq).should eq([2])
      finish(server, client)
    end

    it "streams a section into an IO" do
      server, client = session do |fake|
        fake.expect "a1 UID FETCH 42 BODY.PEEK[1.2]<1024.11>"
        fake.send "* 3 FETCH (UID 42 BODY[1.2]<1024> {11}\r\nhello world)"
        fake.send "a1 OK done"
        fake.expect "a2 UID FETCH 42 BINARY.PEEK[2]"
        fake.send_raw "* 3 FETCH (BINARY[2] ~{4}\r\n\u0000\u0001\u0002\u0003 UID 42)\r\n"
        fake.send "a2 OK done"
        fake.expect "a3 UID FETCH 99 BODY.PEEK[]<0.10>"
        fake.send "a3 OK done"
        fake.expect "a4 UID FETCH 42 BODY.PEEK[TEXT]"
        fake.send "* 3 FETCH (UID 42 BODY[TEXT] \"short\")"
        fake.send "a4 OK done"
      end
      io = IO::Memory.new
      written = client.uid_fetch_section(
        42,
        "1.2",
        io,
        partial: {1024, 11},
      )
      written.should eq(11)
      io.to_s.should eq("hello world")
      io = IO::Memory.new
      written = client.uid_fetch_section(
        42,
        "2",
        io,
        binary: true,
      )
      written.should eq(4)
      io.to_slice.should eq(Bytes[0, 1, 2, 3])
      written = client.uid_fetch_section(
        99,
        "",
        IO::Memory.new,
        partial: 0...10,
      )
      written.should be_nil
      io = IO::Memory.new
      written = client.uid_fetch_section(
        42,
        "TEXT",
        io,
      )
      written.should eq(5)
      io.to_s.should eq("short")
      finish(server, client)
    end

    it "stores flags and reports MODIFIED" do
      server, client = session do |fake|
        fake.expect "a1 UID STORE 7,9 (UNCHANGEDSINCE 320162338) +FLAGS.SILENT (\\Seen)"
        fake.send "* 5 FETCH (UID 7 MODSEQ (320162342))"
        fake.send "a1 OK [MODIFIED 9] Conditional STORE failed"
        fake.expect "a2 UID STORE 3 FLAGS ($Important)"
        fake.send "* 1 FETCH (UID 3 FLAGS ($Important))"
        fake.send "a2 OK done"
        fake.expect "a3 UID STORE 3 -FLAGS.SILENT (\\Flagged)"
        fake.send "a3 OK done"
      end
      result = client.uid_store(
        [7, 9],
        [IMAP::Flags::SEEN],
        unchanged_since: 320162338_u64,
      )
      result.modified.should eq([9])
      result.fetched.map(&.modseq).should eq([320162342])
      result = client.uid_store(
        3,
        ["$Important"],
        IMAP::StoreMode::Replace,
        silent: false,
      )
      result.fetched.first.flags.should eq(["$Important"])
      stored = client.uid_store(
        3,
        [IMAP::Flags::FLAGGED],
        :remove,
      )
      stored.modified.should be_empty
      finish(server, client)
    end

    it "copies and moves with MOVE" do
      server, client = session do |fake|
        fake.expect "a1 UID COPY 1:3 Archive"
        fake.send "a1 OK [COPYUID 7 1:3 100:102] Copied"
        fake.expect "a2 UID MOVE 5 Trash"
        fake.send "* OK [COPYUID 7 5 200] Moved UIDs."
        fake.send "* 2 EXPUNGE"
        fake.send "a2 OK Move completed."
      end
      copied = IMAP::CopyUID.new(
        7,
        [1_u32, 2_u32, 3_u32],
        [100_u32, 101_u32, 102_u32],
      )
      client.uid_copy(1..3, "Archive").should eq(copied)
      moved = IMAP::CopyUID.new(
        7,
        [5_u32],
        [200_u32],
      )
      client.uid_move(5, "Trash").should eq(moved)
      finish(server, client)
    end

    it "falls back to COPY, STORE and UID EXPUNGE without MOVE" do
      server, client = session("IMAP4rev1 UIDPLUS") do |fake|
        fake.expect "a1 UID COPY 5,8 Trash"
        fake.send "a1 OK [COPYUID 7 5,8 200:201] Copied"
        fake.expect "a2 UID STORE 5,8 +FLAGS.SILENT (\\Deleted)"
        fake.send "a2 OK done"
        fake.expect "a3 UID EXPUNGE 5,8"
        fake.send "* 3 EXPUNGE"
        fake.send "* 2 EXPUNGE"
        fake.send "a3 OK done"
      end
      client.uid_move([8, 5], "Trash").should_not(be_nil).destination.should eq([200, 201])
      finish(server, client)
    end

    it "refuses to move without MOVE and UIDPLUS" do
      server, client = session("IMAP4rev1") { }
      expect_raises(Error, /neither MOVE nor UIDPLUS/) { client.uid_move(5, "Trash") }
      finish(server, client)
    end

    it "appends with a synchronizing literal" do
      message = "Subject: Hi\r\n\r\nHello John\r\n"
      server, client = session("IMAP4rev1 UIDPLUS") do |fake|
        fake.expect %(a1 APPEND Sent (\\Seen) "18-Dec-2026 10:00:00 +0000" {#{message.bytesize}})
        fake.send "+ Ready for literal data"
        fake.read_bytes(message.bytesize).should eq(message)
        fake.expect ""
        fake.send "a1 OK [APPENDUID 38505 3955] APPEND completed"
        fake.expect "a2 APPEND Sent {5}"
        fake.send "a2 NO [TOOBIG] Message too large"
        fake.expect "a3 NOOP"
        fake.send "a3 OK done"
      end
      uid = client.append(
        "Sent",
        message,
        [IMAP::Flags::SEEN],
        Time.utc(2026, 12, 18, 10, 0, 0),
      )
      uid.should eq(IMAP::AppendUID.new(38505, 3955))
      error = expect_raises(IMAP::CommandError, /TOOBIG/) { client.append("Sent", "12345") }
      error.response.status.should eq(IMAP::Status::NO)
      client.noop
      finish(server, client)
    end

    it "appends with LITERAL+ and from an IO" do
      server, client = session do |fake|
        fake.expect "a1 APPEND INBOX {5+}"
        fake.read_bytes(5).should eq("hello")
        fake.expect ""
        fake.send "a1 OK APPEND completed"
        fake.expect "a2 APPEND INBOX {3+}"
        fake.read_bytes(3).should eq("abc")
        fake.expect ""
        fake.send "a2 OK APPEND completed"
      end
      client.append("inbox", IO::Memory.new("hello")).should be_nil
      io = IO::Memory.new("abcdef")
      client.append(
        "INBOX",
        io.as(IO),
        size: 3,
      )
      finish(server, client)
    end

    it "appends binary literals only with BINARY" do
      server, client = session("IMAP4rev1 BINARY") do |fake|
        fake.expect "a1 APPEND INBOX ~{3}"
        fake.send "+ go ahead"
        fake.read_bytes(3).should eq("a\u0000b")
        fake.expect ""
        fake.send "a1 OK done"
      end
      client.append(
        "INBOX",
        Bytes[97, 0, 98],
        binary: true,
      )
      finish(server, client)

      server, client = session { }
      expect_raises(Error, /BINARY/) do
        client.append(
          "INBOX",
          "x",
          binary: true,
        )
      end
      finish(server, client)
    end
  end

  describe "errors" do
    it "raises CommandError on NO and BAD and stays usable" do
      server, client = session do |fake|
        fake.expect "a1 SELECT Missing"
        fake.send "a1 NO [NONEXISTENT] Mailbox doesn't exist: Missing"
        fake.expect "a2 BOGUS"
        fake.send "a2 BAD Error in IMAP command BOGUS: Unknown command."
        fake.expect "a3 NOOP"
        fake.send "a3 OK NOOP completed."
      end
      error = expect_raises(IMAP::CommandError, "NO [NONEXISTENT] Mailbox doesn't exist: Missing") { client.select("Missing") }
      error.response.code.should_not(be_nil).name.should eq("NONEXISTENT")
      expect_raises(IMAP::CommandError, /BAD/) { client.command("BOGUS") }
      client.noop
      finish(server, client)
    end

    it "fails pending commands when the server disconnects" do
      events = [] of IMAP::Event
      server, client = session do |fake|
        fake.expect "a1 NOOP"
        fake.close
      end
      client.on_event { |event| events << event }
      within { expect_raises(ConnectionError) { client.noop } }
      server.finish
      wait_until { client.closed? }
      disconnected = events.last.as(IMAP::Event::Disconnected)
      disconnected.error.should be_a(ConnectionError)
      expect_raises(ConnectionError) { client.noop }
    end

    it "reports BYE and the following disconnect" do
      events = [] of IMAP::Event
      server, client = session do |fake|
        fake.expect "a1 NOOP"
        fake.send "* BYE Server shutting down"
        fake.close
      end
      client.on_event { |event| events << event }
      within { expect_raises(ConnectionError, /shutting down/) { client.noop } }
      server.finish
      events[0].as(IMAP::Event::Bye).text.should eq("Server shutting down")
      events[1].as(IMAP::Event::Disconnected).error.should_not(be_nil).message.to_s.should contain("shutting down")
    end

    it "closes the session on a protocol violation" do
      events = [] of IMAP::Event
      server, client = session do |fake|
        fake.expect "a1 NOOP"
        fake.send "* 1 FETCH (FLAGS"
      end
      client.on_event { |event| events << event }
      within { expect_raises(ProtocolError) { client.noop } }
      server.finish
      client.closed?.should be_true
      events.last.as(IMAP::Event::Disconnected).error.should be_a(ProtocolError)
    end

    it "keeps reading when an event callback raises" do
      server, client = session do |fake|
        fake.expect "a1 NOOP"
        fake.send "* 3 EXISTS"
        fake.send "a1 OK done"
      end
      client.on_event { |_| raise "boom" }
      client.noop
      finish(server, client)
    end
  end

  describe "events and IDLE" do
    it "delivers events during other commands and returns them as responses" do
      events = [] of IMAP::Event
      server, client = session do |fake|
        fake.expect "a1 NOOP"
        fake.send "* 22 EXPUNGE"
        fake.send "* 23 EXISTS"
        fake.send "* 14 FETCH (FLAGS (\\Seen \\Deleted))"
        fake.send "* OK [ALERT] Mailbox almost full"
        fake.send "a1 OK NOOP completed."
        fake.expect "a2 X-CUSTOM \"two words\" (\\Seen) 5"
        fake.send "* 24 EXISTS"
        fake.send "* X-CUSTOM done"
        fake.send "a2 OK done"
      end
      client.on_event { |event| events << event }
      client.noop
      events.map(&.class).should eq([IMAP::Event::Expunge, IMAP::Event::Exists, IMAP::Event::FlagsChanged, IMAP::Event::Alert])
      events[2].as(IMAP::Event::FlagsChanged).uid.should be_nil
      responses = client.command(
        "X-CUSTOM",
        "two words",
        [IMAP::Atom.new("\\Seen")],
        5,
      )
      responses.size.should eq(3)
      responses[1].as(IMAP::Untagged).data.should eq(["done"])
      responses[2].as(IMAP::Tagged).ok?.should be_true
      events.last.as(IMAP::Event::Exists).count.should eq(24)
      finish(server, client)
    end

    it "idles until done and delivers pushed changes" do
      events = Channel(IMAP::Event).new(10)
      from_block = [] of IMAP::Event
      server, client = session do |fake|
        fake.expect "a1 IDLE"
        fake.send "+ idling"
        fake.send "* 4 EXISTS"
        fake.send "* 2 EXPUNGE"
        fake.send "* VANISHED 5:6"
        fake.send "* 1 FETCH (UID 10 FLAGS (\\Seen) MODSEQ (5))"
        fake.send "* OK [ALERT] Maintenance at noon"
        fake.send "* OK Still here"
        fake.expect "DONE"
        fake.send "a1 OK Idle completed."
        fake.expect "a2 NOOP"
        fake.send "a2 OK done"
      end
      client.on_event { |event| events.send(event) }
      client.done # no effect outside IDLE
      idle_done = Channel(Nil).new(1)
      spawn do
        client.idle { |event| from_block << event }
        idle_done.send(nil)
      end
      received = Array(IMAP::Event).new(5) do
        select
        when event = events.receive then event
        when timeout(3.seconds) then raise "No event"
        end
      end
      received.map(&.class).should eq([IMAP::Event::Exists, IMAP::Event::Expunge, IMAP::Event::Vanished,
                                       IMAP::Event::FlagsChanged, IMAP::Event::Alert])
      from_block.size.should eq(5)
      client.done
      select
      when idle_done.receive
      when timeout(3.seconds) then raise "IDLE did not end"
      end
      client.noop
      finish(server, client)
    end

    it "lets the block end IDLE" do
      server, client = session do |fake|
        fake.expect "a1 IDLE"
        fake.send "+ idling"
        fake.send "* 9 EXISTS"
        fake.expect "DONE"
        fake.send "a1 OK Idle completed."
      end
      within { client.idle { |event| client.done if event.is_a?(IMAP::Event::Exists) } }
      finish(server, client)
    end

    it "re-issues IDLE after the interval" do
      server, client = session do |fake|
        fake.expect "a1 IDLE"
        fake.send "+ idling"
        fake.expect "DONE"
        fake.send "a1 OK Idle completed."
        fake.expect "a2 IDLE"
        fake.send "+ idling"
        fake.expect "DONE"
        fake.send "a2 OK Idle completed."
        fake.expect "a3 IDLE"
        fake.send "+ idling"
        fake.send "* 7 EXISTS"
        fake.expect "DONE"
        fake.send "a3 OK Idle completed."
      end
      client.idle_interval = 50.milliseconds
      count = 0
      within do
        client.idle do |event|
          count += 1
          client.done if event.is_a?(IMAP::Event::Exists)
        end
      end
      count.should eq(1)
      finish(server, client)
    end

    it "raises when IDLE is rejected or the connection drops" do
      server, client = session do |fake|
        fake.expect "a1 IDLE"
        fake.send "a1 BAD IDLE not supported"
        fake.expect "a2 IDLE"
        fake.send "+ idling"
        fake.close
      end
      expect_raises(IMAP::CommandError) { client.idle }
      within { expect_raises(ConnectionError) { client.idle } }
      server.finish
    end

    it "returns when the server ends IDLE" do
      server, client = session do |fake|
        fake.expect "a1 IDLE"
        fake.send "+ idling"
        fake.send "a1 OK Idle terminated"
      end
      within { client.idle }
      finish(server, client)
    end
  end

  # These run on several threads with `-Dpreview_mt`.
  describe "concurrency" do
    it "runs commands from many fibers while events and capabilities arrive" do
      count = 20
      server, client = session do |fake|
        count.times do |i|
          line = fake.read_line
          tag, command = line.split(' ', 2)
          raise "Unexpected command #{line.inspect}" unless command == "NOOP"
          fake.send "* CAPABILITY IMAP4rev1 IDLE X-ROUND#{i}"
          fake.send "* #{i + 1} EXISTS"
          fake.send "#{tag} OK done"
        end
      end
      events = Atomic(Int32).new(0)
      results = Channel(Exception?).new(count + 1)
      spawn do
        count.times do
          client.on_event { events.add(1) }
          Fiber.yield
        end
        results.send(nil)
      rescue ex
        results.send(ex)
      end
      count.times do
        spawn do
          client.noop
          client.capable?("IDLE").should be_true
          results.send(nil)
        rescue ex
          results.send(ex)
        end
      end
      (count + 1).times do
        select
        when ex = results.receive then raise ex if ex
        when timeout(5.seconds) then raise "Fibers did not finish"
        end
      end
      client.capabilities.should contain("X-ROUND#{count - 1}")
      events.get.should be > 0
      finish(server, client)
    end

    it "never leaves a done signal for the next IDLE" do
      rounds = 30
      allowed = Atomic(Bool).new(false)
      server, client = session do |fake|
        rounds.times do |i|
          tag = "a#{i + 1}"
          fake.expect "#{tag} IDLE"
          fake.send "+ idling"
          fake.send "* #{i + 1} EXISTS"
          fake.expect "DONE"
          raise "#{tag} IDLE ended before done was called" unless allowed.get
          fake.send "#{tag} OK Idle completed."
        end
      end
      exists = Channel(Nil).new(rounds)
      client.on_event { |event| exists.send(nil) if event.is_a?(IMAP::Event::Exists) }
      rounds.times do
        allowed.set(false)
        result = Channel(Exception?).new(1)
        spawn do
          client.idle
          result.send(nil)
        rescue ex
          result.send(ex)
        end
        select
        when exists.receive
        when timeout(3.seconds) then raise "No event during IDLE"
        end
        sleep 2.milliseconds
        allowed.set(true)
        # Keep calling done while IDLE ends, racing with its cleanup.
        deadline = Time.instant + 3.seconds
        loop do
          client.done
          select
          when ex = result.receive
            raise ex if ex
            break
          else
            raise "IDLE did not end" if Time.instant > deadline
            Fiber.yield
          end
        end
      end
      finish(server, client)
    end
  end
end
