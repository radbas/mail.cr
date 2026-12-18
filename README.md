# Mail.cr

Dependency-free mail library for Crystal: send mail over **SMTP**, access mailboxes over **IMAP**, and build and parse
**MIME** messages. It is meant to back a mail client app, not to be one.

The layers do not know each other: `MIME` is pure data, the protocol clients move bytes, and the application passes
data between them.

## Installation

1. Add the dependency to your `shard.yml`:

   ```yaml
   dependencies:
     radbas-mail:
       github: radbas/mail.cr
   ```

2. Run `shards install`

## Usage

```crystal
require "radbas-mail"

include Radbas::Mail

msg = MIME::Builder.build do |b|
  b.from "John Doe <john@example.com>"
  b.to "jane@example.com"
  b.subject "Hello"
  b.text "Hi Jane!\n"
end

SMTP::Client.open("smtp.example.com", 587) do |smtp|
  smtp.authenticate(SASL::Plain.new("john@example.com", "secret"))
  smtp.send(msg.envelope_from.not_nil!, msg.envelope_recipients, msg.to_s)
end
```

The guides assume `include Radbas::Mail`.

## Guides

- [Messages](https://github.com/radbas/mail.cr/blob/main/guide/messages.md): building, parsing, reply and forward
- [Sending mail](https://github.com/radbas/mail.cr/blob/main/guide/smtp.md): SMTP connections, TLS, streamed sending
- [Reading mailboxes](https://github.com/radbas/mail.cr/blob/main/guide/imap.md): IMAP search, fetch, streaming, flags, move, sync
- [Push events](https://github.com/radbas/mail.cr/blob/main/guide/events.md): IMAP events and IDLE
- [Authentication](https://github.com/radbas/mail.cr/blob/main/guide/authentication.md): PLAIN, LOGIN, XOAUTH2, OAUTHBEARER
- [Errors](https://github.com/radbas/mail.cr/blob/main/guide/errors.md): error classes and wire logging

## Development

```sh
crystal spec
crystal tool format --check
```

Protocol specs run against a scripted fake server. Integration specs need [GreenMail](https://greenmail-mail-test.github.io/greenmail/):

```sh
docker run --rm -d --name greenmail -p 3025:3025 -p 3143:3143 greenmail/standalone
MAIL_IT=1 crystal spec spec/integration
```

Scope and architecture: [DESIGN.md](https://github.com/radbas/mail.cr/blob/main/DESIGN.md).

## Contributing

1. Fork it (<https://github.com/radbas/mail.cr/fork>)
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create a new Pull Request

## Contributors

- [Johannes Rabausch](https://github.com/jrabausch) - creator and maintainer
