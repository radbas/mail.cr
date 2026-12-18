# Reading mailboxes

`IMAP::Client` is one IMAP session with typed results. Its methods are safe to call from several fibers, also on
different threads (`-Dpreview_mt`): commands run one at a time. Changes the server pushes arrive as [events](events.md).

```crystal
IMAP::Client.open("imap.example.com") do |imap|
  imap.login("john@example.com", "secret")
  imap.select("INBOX")
  uids = imap.uid_search("UNSEEN")
  imap.uid_fetch(uids, ["FLAGS", "ENVELOPE"]).each do |result|
    puts result.envelope.try(&.subject)
  end
end
```

The block form logs out and closes the connection afterwards.

## Connecting

`tls:` defaults to `:implicit` on port 993. With `:start_tls` or `:none` the port defaults to 143, and `:start_tls`
raises if the server does not offer STARTTLS. `tls_context:`, `connect_timeout:` and `read_timeout:` work as for
[SMTP](smtp.md#connecting); keep `read_timeout` longer than the IDLE interval.

Log in with `login(username, password)`, or with `authenticate` and a [SASL mechanism](authentication.md).
`capabilities`, `capable?("MOVE")`, `enable("QRESYNC")`, `id(name: "my-app")` and `namespace` are available too.

## Mailboxes

```crystal
mailboxes = imap.list
sent = mailboxes.find { |mailbox| mailbox.special_use.try(&.sent?) }

status = imap.select("INBOX") # or examine for read-only
status.exists                 # number of messages
status.uid_validity

imap.status("Archive").unseen # without selecting it
```

`create`, `delete`, `rename`, `subscribe`, `unsubscribe`, `unselect` and `close_mailbox` (which expunges) do what
their names say. Pass mailbox names back exactly as `list` returns them; encoding them for the wire is done for you.

## Searching and fetching

Message commands are UID-based. `fetch` is the only command that takes sequence numbers.

```crystal
uids = imap.uid_search("UNSEEN SINCE 1-Dec-2026")
uids = imap.uid_search(["FROM", "John Doe", "SINCE", Time.utc(2026, 12, 1)]) # encoded for you

imap.uid_fetch(uids, ["FLAGS", "ENVELOPE", "BODYSTRUCTURE", "RFC822.SIZE"]).each do |result|
  result.uid
  result.flags
  result.envelope.try(&.subject) # raw: decode with MIME::EncodedWord.decode
  result.body_structure.try(&.attachments)
end
```

Sets can be a single UID, an array, a range (`100..` ends at `*`) or an `IMAP::SequenceSet`.

## Streaming message content

`uid_fetch_section` streams one section into an IO without buffering it. Sections come from the body structure:

```crystal
result.body_structure.try &.attachments.each do |part|
  File.open(part.filename || "part-#{part.section}", "w") do |file|
    imap.uid_fetch_section(result.uid.not_nil!, part.section, file, binary: imap.capable?("BINARY"))
  end
end
```

The empty section is the whole message, ready for [`MIME::Message.parse`](messages.md#parsing):

```crystal
io = IO::Memory.new
imap.uid_fetch_section(uid, "", io)
message = MIME::Message.parse(io.to_slice)
```

`partial: {offset, length}` fetches a slice. `binary: true` lets the server decode the transfer encoding.

## Changing messages

```crystal
imap.uid_store(uids, [IMAP::Flags::SEEN])                 # add
imap.uid_store(uids, [IMAP::Flags::SEEN], mode: :remove)
imap.uid_copy(uids, "Archive")
imap.uid_move(uids, "Archive")
imap.uid_store(uids, [IMAP::Flags::DELETED])
imap.uid_expunge(uids)

imap.append(sent.name, msg.to_s, flags: [IMAP::Flags::SEEN]) if sent
```

Without MOVE, `uid_move` falls back to copy, store and UID EXPUNGE. That needs UIDPLUS, because a plain EXPUNGE would
also remove other deleted messages, so on servers with neither it raises before changing anything. `uid_copy`,
`uid_move` and `append` return the new UIDs when the server supports UIDPLUS.

## Synchronizing

With CONDSTORE and QRESYNC a client can catch up on changes since its last session:

```crystal
status = imap.select("INBOX", qresync: IMAP::QResync.new(cached_uid_validity, cached_modseq))
changed = imap.uid_fetch(IMAP::SequenceSet.all, ["FLAGS"], changed_since: cached_modseq)
```

Expunged messages arrive as `Event::Vanished`. If `status.uid_validity` differs from the cached value, the cache is
invalid. `uid_store` accepts `unchanged_since:` for conditional flag changes.

## Other commands

Anything without a dedicated method goes through `command`. Arguments are encoded like search criteria:

```crystal
imap.command("GETQUOTAROOT", "INBOX")
```

A tagged NO or BAD raises `IMAP::CommandError`; the session stays usable.
