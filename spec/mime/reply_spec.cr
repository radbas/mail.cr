require "./mime_helper"

include Radbas::Mail

private ORIGINAL = MIME::Message.parse(<<-EOM)
  From: Jane Roe <jane@example.com>
  To: John Doe <john@example.com>, Bob <bob@example.com>
  Cc: carol@example.com, JOHN@example.com, Bob <BOB@example.com>
  Bcc: hidden@example.com
  Subject: AW: Re: RE: Lunch
  Message-ID: <m3@example.com>
  References: <m1@example.com> <m2@example.com>

  Lunch at noon?
  EOM

describe "MIME.reply" do
  it "replies to the sender with threading headers" do
    reply = MIME.reply(ORIGINAL).from("john@example.com").text("Sure").build
    reply.to.map(&.email).should eq(["jane@example.com"])
    reply.cc.should be_empty
    reply.subject.should eq("Re: Lunch")
    reply.in_reply_to.should eq("m3@example.com")
    reply.references.should eq(["m1@example.com", "m2@example.com", "m3@example.com"])
  end

  it "replies to all except me, without duplicates" do
    reply = MIME.reply(
      ORIGINAL,
      all: true,
      me: [MIME::Address.new("john@example.com")],
    ).build
    reply.to.map(&.email).should eq(["jane@example.com"])
    reply.cc.map(&.email).should eq(["bob@example.com", "carol@example.com"])
    reply.bcc.should be_empty
  end

  it "prefers Reply-To" do
    original = MIME::Message.parse("From: jane@example.com\nReply-To: list@example.com\nSubject: x\n\n")
    MIME.reply(original).build.to.map(&.email).should eq(["list@example.com"])
  end

  it "replies to the original recipients of one's own message" do
    original = MIME::Message.parse("From: john@example.com\nTo: jane@example.com\n\n")
    MIME.reply(original, me: ["JOHN@example.com"]).build.to.map(&.email).should eq(["jane@example.com"])
  end

  it "builds References from In-Reply-To and trims long chains" do
    original = MIME::Message.parse("Message-ID: <b@x>\nIn-Reply-To: <a@x>\n\n")
    MIME.reply(original).build.references.should eq(["a@x", "b@x"])
    ids = (1..30).map { |i| "<r#{i}@x>" }.join(' ')
    long = MIME::Message.parse("Message-ID: <last@x>\nReferences: #{ids}\n\n")
    references = MIME.reply(long).build.references
    references.size.should eq(MIME::MAX_REFERENCES)
    references.first.should eq("r1@x")
    references.last.should eq("last@x")
  end

  it "handles a message without subject or Message-ID" do
    reply = MIME.reply(MIME::Message.parse("From: jane@example.com\n\n")).build
    reply.subject.should eq("Re:")
    reply.in_reply_to.should be_nil
    reply.references.should be_empty
  end

  it "yields the builder" do
    reply = MIME.reply(
      ORIGINAL,
      all: true,
      &.text("ok")
    )
    reply.text.should eq("ok")
  end
end

describe "MIME.forward" do
  it "attaches the original as message/rfc822 without Bcc" do
    forward = MIME.forward(ORIGINAL) do |b|
      b.from "john@example.com"
      b.to "dave@example.com"
      b.text "FYI"
    end
    forward.subject.should eq("Fwd: AW: Re: RE: Lunch")
    parsed = MIME::Message.parse(forward.to_s)
    parsed.text_body.should_not(be_nil).text.should eq("FYI")
    attachment = parsed.attachments.first
    attachment.content_type.should eq("message/rfc822")
    attachment.filename.should eq("AW_ Re_ RE_ Lunch.eml")
    inner = attachment.message.should_not(be_nil)
    inner.subject.should eq("AW: Re: RE: Lunch")
    inner.text.should eq("Lunch at noon?")
    inner.bcc.should be_empty
  end

  it "does not stack Fwd prefixes" do
    original = MIME::Message.parse("Subject: Fwd: FW: news\n\n")
    MIME.forward(original).build.subject.should eq("Fwd: news")
  end
end
