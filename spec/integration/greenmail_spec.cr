require "../spec_helper"

# Integration specs against GreenMail (SMTP + IMAP). Run only with MAIL_IT=1:
#
# ```sh
# docker run --rm -d --name greenmail -p 3025:3025 -p 3143:3143 greenmail/standalone
# MAIL_IT=1 crystal spec spec/integration
# ```
#
# GreenMail's default standalone setup has authentication disabled: any password is
# accepted and mailboxes are created on first delivery.
include Radbas::Mail

GM_HOST      = ENV["GREENMAIL_HOST"]? || "127.0.0.1"
GM_SMTP_PORT = (ENV["GREENMAIL_SMTP_PORT"]? || "3025").to_i
GM_IMAP_PORT = (ENV["GREENMAIL_IMAP_PORT"]? || "3143").to_i

if ENV["MAIL_IT"]? == "1"
  describe "GreenMail round trip" do
    it "sends over SMTP, fetches over IMAP and parses the result" do
      token = Random::Secure.hex(6)
      recipient = "john.#{token}@example.com"
      msg = MIME::Builder.build do |b|
        b.from "Jane Roe <jane@example.com>"
        b.to "John Doe <#{recipient}>"
        b.subject "Round trip #{token} – Grüße"
        b.text "Hello John,\n.dot-stuffed line\n"
        b.html "<p>Hello <b>John</b></p>"
        b.attach "report.bin", Bytes.new(100_000) { |i| (i % 256).to_u8 }
      end

      SMTP::Client.open(
        GM_HOST,
        GM_SMTP_PORT,
        tls: :none,
        helo_domain: "client.example.com",
      ) do |smtp|
        smtp.send(
          msg.envelope_from.should_not(be_nil),
          msg.envelope_recipients,
          msg.to_s,
        )
      end

      IMAP::Client.open(
        GM_HOST,
        GM_IMAP_PORT,
        tls: :none,
      ) do |imap|
        imap.login(recipient, "secret")
        imap.select("INBOX").exists.should_not(be_nil).should be > 0
        uids = [] of UInt32
        20.times do
          uids = imap.uid_search(["SUBJECT", token])
          break unless uids.empty?
          sleep 100.milliseconds
        end
        uids.size.should eq(1)

        result = imap.uid_fetch(uids, ["ENVELOPE", "BODYSTRUCTURE", "FLAGS"]).first
        result.envelope.should_not(be_nil).message_id.should eq("<#{msg.message_id}>")
        attachment = result.body_structure.should_not(be_nil).attachments.first
        attachment.filename.should eq("report.bin")

        io = IO::Memory.new
        imap.uid_fetch_section(
          uids.first,
          "",
          io,
        )
        parsed = MIME::Message.parse(io.to_slice)
        parsed.subject.should eq("Round trip #{token} – Grüße")
        parsed.text_body.should_not(be_nil).text.should eq("Hello John,\n.dot-stuffed line\n")
        parsed.html_body.should_not(be_nil).text.should contain("<b>John</b>")
        parsed.attachments.first.decoded_body.size.should eq(100_000)

        partial = IO::Memory.new
        imap.uid_fetch_section(
          uids.first,
          attachment.section,
          partial,
          partial: {0, 10},
        )
        partial.size.should eq(10)

        imap.uid_store(
          uids,
          [IMAP::Flags::SEEN],
          :add,
        )
        imap.uid_fetch(uids, ["FLAGS"]).first.flags.should_not(be_nil).should contain(IMAP::Flags::SEEN)

        appended = msg.to_s
        imap.create("Sent-#{token}")
        imap.append(
          "Sent-#{token}",
          appended,
          flags: [IMAP::Flags::SEEN],
        )
        imap.status("Sent-#{token}", ["MESSAGES"]).exists.should eq(1)
      end
    end

    it "delivers EXISTS events while idling" do
      recipient = "idle.#{Random::Secure.hex(6)}@example.com"
      # Deliver one message first so the mailbox exists.
      send = ->(subject : String) do
        msg = MIME::Builder.build do |b|
          b.from "jane@example.com"
          b.to recipient
          b.subject subject
          b.text "hi"
        end
        SMTP::Client.open(
          GM_HOST,
          GM_SMTP_PORT,
          tls: :none,
        ) do |smtp|
          smtp.send(
            msg.envelope_from.should_not(be_nil),
            msg.envelope_recipients,
            msg.to_s,
          )
        end
      end
      send.call("first")

      IMAP::Client.open(
        GM_HOST,
        GM_IMAP_PORT,
        tls: :none,
      ) do |imap|
        imap.login(recipient, "secret")
        imap.select("INBOX")
        events = [] of IMAP::Event
        spawn do
          sleep 200.milliseconds
          send.call("second")
        end
        spawn do
          sleep 10.seconds
          imap.done # give up; the assertion below fails
        end
        imap.idle do |event|
          events << event
          imap.done if event.is_a?(IMAP::Event::Exists)
        end
        exists = events.find(&.is_a?(IMAP::Event::Exists))
        exists.should be_a(IMAP::Event::Exists)
      end
    end
  end
end
