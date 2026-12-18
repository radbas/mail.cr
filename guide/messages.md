# Messages

`MIME` builds, serializes and parses RFC 5322/MIME messages. It is pure data: no I/O, no global state, and the parser
never raises on malformed mail. Separate builders and messages can be used on any thread, but one instance must not be
changed from two fibers at once.

## Building

```crystal
msg = MIME::Builder.build do |b|
  b.from "John Doe <john@example.com>"
  b.to "jane@example.com"
  b.subject "Quarterly report"
  b.text "Hi Jane,\n\nthe report is attached.\n"
  b.html %(<p>Hi Jane,</p><p>the report is attached.</p><img src="cid:logo@example.com">)
  b.inline "logo.png", File.read("logo.png").to_slice, content_id: "logo@example.com"
  b.attach "report.pdf", File.read("report.pdf").to_slice
end
```

Address methods (`from`, `to`, `cc`, `bcc`, `reply_to`) take strings, which are parsed as address lists, or
`MIME::Address` values, and add to what is already there. `header` adds any other field. The content type of
attachments is guessed from the file name unless `content_type:` is given.

The builder picks the structure: text and HTML become `multipart/alternative`, inline parts wrap the HTML in
`multipart/related`, attachments wrap everything in `multipart/mixed`. Date, Message-ID and MIME-Version are added,
and non-ASCII headers become encoded words.

## Serializing

```crystal
data = msg.to_s # CRLF line endings; Bcc is never written

msg.envelope_from       # Sender, else the first From address; nil if there is none
msg.envelope_recipients # To, Cc and Bcc without duplicates
```

Pass these to [`SMTP::Client#send`](smtp.md). `envelope_from` is nilable because parsed mail may lack a sender.

## Parsing

```crystal
message = MIME::Message.parse(raw) # Bytes or String

message.subject # decoded
message.from    # Array(MIME::Address)
message.date    # Time?

message.text_body.try(&.text) # UTF-8 with LF line endings, format=flowed unwrapped
message.html_body.try(&.text)

message.attachments.each do |part|
  File.write(part.filename || "attachment", part.decoded_body)
end

message.find_by_content_id("cid:logo@example.com") # resolve cid: references in HTML
```

`text_body` and `html_body` return a `MIME::Part`, not a string, so the charset and headers stay available. Parts
form a tree: `parts`, `each_part` and `all_parts` walk it, and a `message/rfc822` part has the embedded message in
`message`.

Problems in malformed mail (bad Base64, unknown charsets, missing boundaries, …) end up in `part.warnings` instead of
raising.

## Reply and forward

`MIME.reply` and `MIME.forward` return a builder that is already filled in. Add From and a body, then build:

```crystal
reply = MIME.reply(original, all: true, me: ["john@example.com"])
  .from("John Doe <john@example.com>")
  .text("Thanks!\n")
  .build

forward = MIME.forward(original) do |b|
  b.from "john@example.com"
  b.to "jane@example.com"
  b.text "FYI\n"
end
```

A reply goes to Reply-To, else From. With `all: true` the original To and Cc go to Cc. Addresses in `me` are left
out. The subject gets one `Re:` prefix, and In-Reply-To and References thread the reply.

A forward gets one `Fwd:` prefix and attaches the original unchanged as `message/rfc822`, so its attachments travel
along. The original is not quoted into the body.
