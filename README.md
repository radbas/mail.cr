# radbas-mail

A dependency-free Crystal library for sending mail over **SMTP**, accessing mailboxes over **IMAP** and building and parsing **MIME** messages. It is meant to back a mail client app, not to be one. See [DESIGN.md](DESIGN.md) for scope and architecture.

- `Radbas::Mail::MIME`: build, serialize and leniently parse RFC 5322/MIME messages. Pure data, no I/O, never raises on malformed mail.
- `Radbas::Mail::SMTP`: submit messages: STARTTLS, AUTH, SIZE, 8BITMIME, SMTPUTF8, streamed DATA.
- `Radbas::Mail::IMAP`: one IMAP session with typed results and push events: IDLE, CONDSTORE/QRESYNC, MOVE, UIDPLUS, SPECIAL-USE, LITERAL+, BINARY, section streaming.
- `Radbas::Mail::SASL`: PLAIN, LOGIN, XOAUTH2, OAUTHBEARER.

The layers do not know each other; the application passes bytes between them.

## Installation

1. Add the dependency to your `shard.yml`:

   ```yaml
   dependencies:
     radbas-mail:
       github: your-github-user/mail.cr
   ```

2. Run `shards install`

## Usage

```crystal
require "radbas-mail"

include Radbas::Mail
```

### Build and send a message

```crystal
msg = MIME::Builder.build do |b|
  b.from "John Doe <john@example.com>"
  b.to "jane@example.com"
  b.subject "Quarterly report"
  b.text "Hi Jane,\n\nthe report is attached.\n"
  b.html "<p>Hi Jane,</p><p>the report is attached.</p>"
  b.attach "report.pdf", File.read("report.pdf").to_slice, content_type: "application/pdf"
end

data = msg.to_s # CRLF line endings; Bcc is never written

SMTP::Client.open("smtp.example.com", 587, tls: :start_tls) do |smtp|
  smtp.authenticate(SASL::Plain.new("john@example.com", "secret"))
  smtp.send(msg.envelope_from.not_nil!, msg.envelope_recipients, data)
end
```

`envelope_from` is nilable because parsed mail may lack a sender. `send` also takes `Bytes` or an `IO`, which is streamed and dot-stuffed on the fly. A 4xx/5xx reply raises `SMTP::ResponseError`.

### Read a mailbox

```crystal
IMAP::Client.open("imap.example.com", 993) do |imap| # implicit TLS by default
  imap.login("john@example.com", "secret")

  sent = imap.list.find { |mailbox| mailbox.special_use.try(&.sent?) }

  status = imap.select("INBOX")
  uids = imap.uid_search("UNSEEN")
  imap.uid_fetch(uids, ["FLAGS", "ENVELOPE", "BODYSTRUCTURE"]).each do |result|
    puts result.envelope.try(&.subject)
    result.body_structure.try &.attachments.each do |part|
      # Stream an attachment to disk without loading it into memory.
      File.open(part.filename || "part-#{part.section}", "w") do |file|
        imap.uid_fetch_section(result.uid.not_nil!, part.section, file)
      end
    end
  end

  # Or fetch and parse a whole message.
  if uid = uids.first?
    io = IO::Memory.new
    imap.uid_fetch_section(uid, "", io)
    message = MIME::Message.parse(io.to_slice)
    puts message.text_body.try(&.text)
  end

  # Save a sent message.
  imap.append(sent.name, msg.to_s, flags: [IMAP::Flags::SEEN]) if sent
end
```

Message commands are UID-based. `IMAP::CommandError` is raised on a tagged NO/BAD; the session stays usable. Anything without a dedicated method is available through `imap.command(name, *args)`.

### Push events

```crystal
events = Channel(IMAP::Event).new(64)
imap = IMAP::Client.open("imap.example.com", 993)
imap.login("john@example.com", "secret")
imap.on_event { |event| events.send(event) } # runs on the reader fiber: never call the client here
imap.select("INBOX")

spawn { imap.idle } # re-issued automatically every 25 minutes
spawn do
  while event = events.receive?
    case event
    when IMAP::Event::Exists       then imap.done # new mail: leave IDLE, then fetch
    when IMAP::Event::Disconnected then break     # reconnecting is up to the app
    end
  end
end
```

The client delivers `Exists`, `Expunge`, `Vanished`, `FlagsChanged`, `Alert`, `Bye` and `Disconnected` events. Open one client per mailbox you want to watch.

### Reply and forward

```crystal
original = MIME::Message.parse(raw_bytes)

reply = MIME.reply(original, all: true, me: ["john@example.com"]) # sets To/Cc, "Re:", In-Reply-To, References
  .from("John Doe <john@example.com>")
  .text("Thanks!\n")
  .build

forward = MIME.forward(original) # "Fwd:", original attached as message/rfc822
  .from("john@example.com")
  .to("jane@example.com")
  .text("FYI\n")
  .build
```

### Errors

Everything raised derives from `Radbas::Mail::Error`:

- `ConnectionError`: socket/TLS failure, timeout or EOF. The client is closed afterwards.
- `ProtocolError`: the server sent something unparseable.
- `AuthenticationError`: login or SASL failure.
- `SMTP::ResponseError`, `IMAP::CommandError`: the server refused a command.

Wire traffic is logged at `debug` level to the `radbas.mail` log source, with credentials redacted.

## Development

```sh
crystal spec
crystal tool format --check
crystal build --no-codegen src/radbas-mail.cr
```

Protocol specs run against a scripted fake server and need no network. Integration specs run against [GreenMail](https://greenmail-mail-test.github.io/greenmail/):

```sh
docker run --rm -d --name greenmail -p 3025:3025 -p 3143:3143 greenmail/standalone
MAIL_IT=1 crystal spec spec/integration
```

## Contributing

1. Fork it (<https://github.com/your-github-user/mail.cr/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## Contributors

- [Johannes Rabausch](https://github.com/your-github-user) - creator and maintainer
