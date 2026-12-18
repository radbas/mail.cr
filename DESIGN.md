# radbas-mail: Design

## 1. Purpose

A dependency-free Crystal library for:

- sending mail over **SMTP**
- accessing mailboxes over **IMAP**
- building and parsing **MIME** messages

It should be complete enough to back a medium-sized mail client app. It does not try to be a mail client itself.

### Goals

- Correct implementation of the relevant RFCs (see §8).
- Usable from Crystal fibers. The IMAP client delivers server-pushed changes.
- Small, readable code with a small public API.

### Non-goals

These belong to the application:

- local storage or cache, sync engine, search index
- UI, HTML sanitizing and rendering
- OAuth2 token acquisition and refresh
- account autodiscovery (autoconfig, SRV)
- connection pooling, retry policies, send queues
- POP3, JMAP, server implementations

## 2. Principles

- **KISS:**
  - Implement only what a client app needs.
  - Expose a raw command escape hatch for everything else.
  - Prefer plain structs and simple methods over abstractions.
  - Avoid generic frameworks.
- **Separation of concerns:**
  - Each layer has one job (§3).
  - Protocol clients move bytes and do not know MIME.
  - MIME has no network code.
- **Stdlib only:** `Socket`, `OpenSSL`, `Base64`, `String` encoding (iconv), `Compress` if it is ever needed, `Log`.
- **Strict out, lenient in:**
  - Generated data (commands, messages) is always standards-compliant.
  - Parsed mail is accepted as leniently as possible: the MIME parser never raises on malformed mail.
  - Protocol responses are parsed strictly; a protocol violation is an error.
- **No hidden I/O:** network calls happen only in explicit client methods. Lazy decoding is pure.

## 3. Architecture

```
              Application
     ┌───────────┼────────────┐
     ▼           ▼            ▼
  SMTP::Client  IMAP::Client  MIME (Part, Builder, Parser)
     │   │        │   │
     │   └──┬─────┘   │
     ▼      ▼         ▼
  Transport   SASL     (MIME has no dependencies)
```

### Dependency rules (enforced by review)

1. `MIME` depends on nothing in this library.
2. `SASL` depends on nothing in this library. It is pure string-in/string-out.
3. `Transport` depends on nothing in this library.
4. `SMTP` and `IMAP` depend only on `Transport`, `SASL` and `Error`. They exchange message data as `Bytes`, `String` or `IO`, never as `MIME::Part`.
5. `SMTP` and `IMAP` do not depend on each other.

The application glues the layers together, for example:

```crystal
msg = MIME::Builder.build { ... }
smtp.send(msg.envelope_from.not_nil!, msg.envelope_recipients, msg.to_s) # envelope_from is nil without a sender
```

## 4. Modules

Source layout: `src/radbas-mail/<module>/…`, for example `src/radbas-mail/imap/client.cr`. Entry point: `src/radbas-mail.cr`, which requires `./radbas-mail/**`. The namespace stays `Radbas::Mail::<Module>`.

### 4.1 Error (`error.cr`)

```
Radbas::Mail::Error
├── ConnectionError       # socket/TLS failures, timeouts, unexpected EOF
├── ProtocolError         # server sent something unparseable
├── AuthenticationError   # SASL failure
├── SMTP::ResponseError   # 4xx/5xx reply (carries the reply)
│   └── SMTP::RecipientsError  # send aborted on refused recipients (carries each reply)
└── IMAP::CommandError    # tagged NO/BAD (carries the response)
```

MIME defines no errors, because it is lenient by design.

### 4.2 Transport (`transport/connection.cr`)

- **Responsibility:** a line-oriented byte stream over TCP, with optional TLS.
- **API:**
  - `Connection.open(host, port, tls : TLS, connect_timeout, read_timeout)`
  - `Connection.new(io)`, used by specs
  - `read_line`: CRLF, with a max length
  - `read_bytes(n)`
  - `copy_bytes(n, to : IO)`
  - `write(…)`, `flush`
  - `starttls(context)`
  - `close`
- `enum TLS { None, StartTLS, Implicit }`
- Logs the wire traffic at `debug` level through `Log.for("radbas.mail")`. Credentials are redacted.
- **Not responsible for:** protocol semantics or reconnecting.

### 4.3 SASL (`sasl/…`)

- **Responsibility:** authentication mechanisms, independent of the protocol.
- **API:** `abstract class Mechanism` with:
  - `name : String`
  - `initial_response : String?`
  - `respond(challenge : String) : String`
- **Implementations:**
  - `Plain`
  - `Login`
  - `XOAuth2`
  - `OAuthBearer` (RFC 7628), with a token supplied by the caller
- Base64 framing and the AUTH/AUTHENTICATE command syntax live in the protocol clients.

### 4.4 MIME (`mime/…`)

- **Responsibility:** represent, build, serialize and parse RFC 5322/MIME messages. It does pure data transformation.

| File | Job |
|---|---|
| `encoding.cr` | Base64 (76-character lines) and Quoted-Printable encode/decode |
| `charset.cr` | Charset conversion to UTF-8 with an alias table and a lossy fallback |
| `encoded_word.cr` | RFC 2047 header encode/decode (B/Q) |
| `headers.cr` | Ordered, case-insensitive, multi-valued headers; folding/unfolding; parameters with RFC 2231 continuations |
| `address.cr` | `Address(name, email)`; parse/format address lists, including groups |
| `part.cr` | `Part`: headers + raw body or children; `content_type`, `charset`, `disposition`, `filename`, `content_id`, `decoded_body : Bytes`, `text : String` |
| `message.cr` | `Message < Part`: typed accessors (subject, from, to, cc, date, message_id, in_reply_to, references); `text_body` and `html_body` (as `Part`, so charset and headers stay available), `attachments`, `find_by_content_id`; `envelope_from`, `envelope_recipients`; `to_s(io)` (CRLF, never writes Bcc) |
| `builder.cr` | DSL that produces a `Message`: chooses the multipart structure (mixed / alternative / related) and the transfer encoding (7bit, QP or base64); adds Message-ID and Date |
| `parser.cr` | `Message.parse(Bytes \| String)`: in-memory and lenient (bare LF, missing boundaries, 8-bit headers, unknown charsets); handles message/rfc822 |
| `reply.cr` | `reply(message, all:, me:)` and `forward(message)` return a pre-filled `Builder` (the app adds From and the body): In-Reply-To, References, `Re:`/`Fwd:` and the reply-all recipient set; a forward attaches the original as `message/rfc822` |
| `flowed.cr` | Decodes `format=flowed` (RFC 3676) |

- KISS: the parser works on in-memory bytes. To avoid loading large messages, a client app fetches sections over IMAP (§4.6) instead of parsing whole messages.

### 4.5 SMTP (`smtp/…`)

- **Responsibility:** submit one or more messages over a single session.
- **`response.cr`:** a multi-line reply with a code, an enhanced status code and text lines.
- **`client.cr`:**

  ```crystal
  SMTP::Client.open(host, port, tls:, helo_domain:) do |smtp|
    smtp.authenticate(SASL::Plain.new(user, pass))
    smtp.send(from, recipients, data)  # data : String | Bytes | IO (streamed); returns SendResult
  end
  ```

  - EHLO falls back to HELO. The client parses the capabilities SIZE, STARTTLS, AUTH, 8BITMIME and SMTPUTF8.
  - When `tls: StartTLS` is set, the client upgrades the connection and then repeats EHLO.
  - DATA is dot-stuffed and streamed while copying from the IO.
  - Also: `rset`, `noop`, `quit`.
  - Raises `SMTP::ResponseError` on 4xx/5xx replies. Every RCPT is tried. By default any refused recipient aborts the transaction with RSET and raises `RecipientsError`, which lists all of them. With `partial: true` the message goes to the accepted recipients and `SendResult#rejected` lists the refused ones (the Jakarta Mail/MailKit model).
- **Concurrency:** synchronous, one client per fiber, no internal fibers.
- **Not responsible for:** MIME, retries, or saving to Sent. The app sends the same bytes with IMAP `append`.

### 4.6 IMAP (`imap/…`)

- **Responsibility:** one authenticated IMAP session with typed results and push events.

| File | Job |
|---|---|
| `response.cr` | Response values (`Tagged`, `Untagged`, `Continuation`, `ResponseCode`) and `CommandError` |
| `parser.cr` | Reads responses from a `Transport::Connection`: atoms, quoted strings, `{n}` literals, NIL, lists. Pure apart from reading. |
| `encoder.cr` | Serializes commands and their arguments: quoting, literals (sync `{n}` or `{n+}` with LITERAL+), sequence sets |
| `utf7.cr` | Modified UTF-7 mailbox name encode/decode |
| `decode.cr` | Lenient helpers that read typed values out of parsed responses |
| `flags.cr`, `sequence_set.cr` | `Flags`, `StoreMode`; `SequenceSet` |
| `mailbox.cr`, `mailbox_status.cr` | `Mailbox`, `SpecialUse`; `MailboxStatus`, `QResync` |
| `envelope.cr`, `body_structure.cr`, `fetch_result.cr` | `Envelope`, `Address`; `BodyStructure`; `FetchResult`, `StoreResult` |
| `uidplus.cr`, `namespace.cr`, `event.cr` | `CopyUID`, `AppendUID`; `Namespaces`; `Event` and its subtypes |
| `client.cr` | The public commands |
| `client/session.cr` | Session setup, the reader fiber, command/response correlation, literals and the IDLE loop |

#### Client API (grouped)

- **Session:** `open(host, port, tls:)`, which runs STARTTLS before the reader fiber starts (there is no public `starttls`); `capabilities`, `enable(*caps)`, `id(**fields)`, `login`, `authenticate(mechanism)`, `logout`, `namespace`.
- **Mailboxes:** `list(ref, pattern)`, which carries SPECIAL-USE flags; `select` and `examine`, which accept CONDSTORE/QRESYNC parameters; `status`, `create`, `delete`, `rename`, `subscribe`, `unsubscribe`.
- **Messages:**
  - `uid_search(criteria)`
  - `uid_fetch(set, items, changed_since: nil)`
  - `uid_fetch_section(uid, section, to : IO, partial: nil)`, which streams a BODY.PEEK[…] or BINARY[…] literal into `to`
  - `uid_store(set, flags, mode, unchanged_since: nil)`
  - `uid_copy` and `uid_move` (with a COPY+STORE+UID EXPUNGE fallback that requires UIDPLUS, because a plain EXPUNGE would also remove other deleted messages), which return COPYUID
  - `uid_expunge`
  - `append(mailbox, data, flags, date)`, which returns APPENDUID
- **Push:** `idle(&block)` and `done`. The client re-issues IDLE automatically after 25 minutes.
- **Escape hatch:** `command(name, *args) : Array(Response)` for anything without its own method.
- **API rule:** the client exposes only UID-based message commands, plus sequence-number FETCH for completeness.

#### Concurrency model

- After the greeting, **one reader fiber** per client reads and parses responses.
- Public methods are serialized by a `Mutex`. Each method:
  1. sends its command
  2. waits on a `Channel` until its tagged completion arrives
  3. returns the untagged responses collected for that tag, or raises `CommandError`
- Every untagged response is also published to the `on_event { |event| }` callback as an `Event`:
  - `Exists`
  - `Expunge`
  - `Vanished`, which carries a `SequenceSet` so a huge UID range is not expanded in memory
  - `FlagsChanged`
  - `Alert`
  - `Bye`
  - `Disconnected`
- Callbacks run on the reader fiber and must not call the client. Apps forward events to their own `Channel`.
- **Not responsible for:** reconnecting, resync logic and multiple connections. The app opens one client per concurrently watched mailbox.

## 5. Data flow examples

- **Send:**
  1. The `MIME::Builder` produces a `Message`.
  2. `message.to_s` gives the data, and `SMTP::Client#send` sends it.
  3. The app optionally `IMAP#append`s the same bytes to Sent.
- **Read:**
  1. `IMAP#uid_fetch` gets ENVELOPE, FLAGS and BODYSTRUCTURE for the list view.
  2. Opening a message fetches the text parts by section.
  3. Attachments stream to a file with `uid_fetch_section`.
  4. Alternatively, the app fetches `BODY.PEEK[]` and parses it with `MIME::Message.parse`.
- **Sync:**
  1. The app stores UIDVALIDITY and HIGHESTMODSEQ.
  2. On reconnect it calls `select(qresync: …)`.
  3. `Vanished` and `FlagsChanged` events update the app's cache.

## 6. Error handling

- Network and TLS failures become `ConnectionError`. The client is closed afterwards and the app must open a new one.
- A server NO/BAD or a 4xx/5xx reply raises a typed error that carries the server's text. The session stays usable.
- MIME parsing never raises. Undecodable bytes are replaced, and the problems are collected in `Part#warnings`.

## 7. Testing

- **Unit specs** per module (`spec/<module>/…`):
  - RFC example vectors for RFC 2047, 2231, 3501/9051 responses and BODYSTRUCTURE samples from Gmail, Dovecot and Exchange
  - round-trips for build → parse and for encode → decode
- **Protocol specs:** a scripted fake server on `UNIXSocket.pair` asserts the exact client lines and replies with canned responses. These specs need no network.
- **Malformed mail corpus:** `spec/fixtures/mail/*.eml`. The parser must not raise on any of them and must extract the expected parts.
- **Integration specs**, run only when `MAIL_IT=1`:
  - GreenMail (SMTP + IMAP) for the round trip of sending, fetching and parsing
  - Dovecot for IDLE, CONDSTORE/QRESYNC, MOVE, UIDPLUS and SPECIAL-USE
- **Required checks:**
  - `crystal spec`
  - `crystal tool format --check`
  - `crystal build --no-codegen src/radbas-mail.cr`

## 8. Standards

| Area | RFCs |
|---|---|
| Message format | 5322, 2045–2047, 2231, 2183, 3676 |
| SMTP | 5321, 3207 (STARTTLS), 4954 (AUTH), 6152 (8BITMIME), 1870 (SIZE), 6531 (SMTPUTF8, pass-through) |
| SASL | 4616 (PLAIN), LOGIN (draft), 7628 (OAUTHBEARER), Google/Microsoft XOAUTH2 |
| IMAP | 3501, 9051 (as far as compatible), 7888 (LITERAL+), 2177 (IDLE), 6154 (SPECIAL-USE), 4315 (UIDPLUS), 6851 (MOVE), 5161 (ENABLE), 2971 (ID), 2342 (NAMESPACE), 7162 (CONDSTORE/QRESYNC), 3516 (BINARY), 6855 (UTF8=ACCEPT) |
| TLS | 8314 (implicit TLS for submission and IMAP) |

## 9. Milestones

1. **Foundation:** `Error`, `Transport::Connection`, `SASL` mechanisms.
2. **MIME core:** encodings, encoded words, headers, addresses, Part/Message, Builder, Parser.
3. **SMTP:** response, client, STARTTLS, AUTH, streaming DATA.
4. **IMAP core:** parser, encoder, UTF-7, response types, client with reader fiber and events, base commands, IDLE.
5. **IMAP client-app extensions:** SPECIAL-USE, UIDPLUS, MOVE, ENABLE, ID, NAMESPACE, CONDSTORE/QRESYNC, section/partial/BINARY streaming.
6. **MIME client helpers:** reply/forward, format=flowed, the malformed corpus and hardening.
7. **Docs:** README, guides in `guide/`, API docs (`crystal docs`).

## 10. Later (only on real demand)

- COMPRESS=DEFLATE
- ESEARCH
- LIST-STATUS
- SORT/THREAD
- Gmail `X-GM-*` attributes
- DSN (RFC 3461)
- SMTP PIPELINING
- CRAM-MD5
