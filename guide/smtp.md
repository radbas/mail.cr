# Sending mail

`SMTP::Client` is a synchronous submission session: open one client per fiber.

```crystal
SMTP::Client.open("smtp.example.com", 587) do |smtp|
  smtp.authenticate(SASL::Plain.new("john@example.com", "secret"))
  smtp.send(msg.envelope_from.not_nil!, msg.envelope_recipients, msg.to_s)
end
```

The block form sends QUIT and closes the connection afterwards, also when the block raises. Without a block, `open`
returns the client, and you call `quit` yourself.

## Connecting

`tls:` takes a `Transport::TLS` value:

- `:start_tls` (default): plain connection, upgraded with STARTTLS. Usually port 587.
- `:implicit`: TLS from the first byte (RFC 8314). Usually port 465.
- `:none`: no TLS, for local relays and tests.

Other options: `helo_domain:` (default `"localhost"`), `tls_context:` for a custom `OpenSSL::SSL::Context::Client`,
`connect_timeout:` and `read_timeout:`.

After connecting, the EHLO capabilities are available:

```crystal
smtp.capabilities    # {"SIZE" => ["35882577"], "AUTH" => ["PLAIN", "LOGIN"], ...}
smtp.auth_mechanisms # ["PLAIN", "LOGIN"]
smtp.max_size        # Int64?
smtp.smtputf8?
smtp.tls?
```

See [Authentication](authentication.md) for the SASL mechanisms.

## Sending

`send(from, recipients, data)` takes the message as `String`, `Bytes` or `IO`. An IO is streamed in chunks and never
loaded into memory. The data is dot-stuffed, bare LF and CR become CRLF, and a final CRLF is added if missing.

The client adds the extensions the server supports:

- `SIZE=` for `String` and `Bytes` data.
- `BODY=8BITMIME` when the data has 8-bit bytes. For an IO pass `eight_bit: true`.
- `SMTPUTF8` when an address is not ASCII.

`send` returns an `SMTP::SendResult` with the final reply in `response`. Every recipient is tried. By default, if the
server refuses any of them, the transaction is reset and `SMTP::RecipientsError` is raised: nobody gets the message, and
`rejected` maps each refused address to the server's reply.

With `partial: true` the message goes to the accepted recipients, and the refused ones are returned in `rejected`.
`RecipientsError` is raised only when all of them are refused:

```crystal
result = smtp.send(from, recipients, data, partial: true)
result.rejected.each do |address, response|
  puts "#{address}: #{response}" # response.transient_failure? means it may work later
end
```

To retry after a partial send, address only the refused recipients, so the others don't get the message twice.

If the server refuses MAIL, DATA or the message itself, or answers a RCPT with 421 (closing), the transaction is reset
and `SMTP::ResponseError` is raised.

## Other commands

`rset`, `noop` and `quit` are available directly. Anything else goes through `command`, which returns the
`SMTP::Response` and raises `SMTP::ResponseError` on a 4xx/5xx reply:

```crystal
smtp.command("VRFY john")
```
