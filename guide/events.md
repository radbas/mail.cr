# Push events

An `IMAP::Client` reads all server responses on its own fiber and publishes each change as an `IMAP::Event`.
Callbacks run on that reader fiber, possibly on another thread, and must not call the client, so forward events to a
channel:

```crystal
events = Channel(IMAP::Event).new(64)
imap = IMAP::Client.open("imap.example.com")
imap.login("john@example.com", "secret")
imap.on_event { |event| events.send(event) }
imap.select("INBOX")

spawn { imap.idle }
spawn do
  while event = events.receive?
    case event
    when IMAP::Event::Exists       then imap.done # new mail: leave IDLE, then fetch
    when IMAP::Event::Disconnected then break     # reconnecting is up to the app
    end
  end
end
```

## Events

- `Exists`: the mailbox now has `count` messages.
- `Expunge`: message `seq` was removed; later sequence numbers shift down.
- `Vanished`: messages with these `uids` were removed (QRESYNC). `earlier?` is true for the report after a resync.
  `uids` is an `IMAP::SequenceSet`, because a server can report huge ranges.
- `FlagsChanged`: the flags of message `seq` (and `uid`, if known) changed.
- `Alert`: text the server wants shown to the user.
- `Bye`: the server is closing the connection.
- `Disconnected`: the connection is gone. `error` is `nil` after `logout` or `close`.

## IDLE

`idle` blocks until `done` is called from another fiber, or the server ends it. It is re-issued every 25 minutes
(`idle_interval`). Commands from other fibers wait while IDLE runs, so call `done` before them. `idle` also takes a
block, which receives events like `on_event` callbacks, on the reader fiber.

Without IDLE, `noop` lets the server report pending changes.

A session has one selected mailbox, so open one client per mailbox you want to watch.
