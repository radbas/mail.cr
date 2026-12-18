# Errors

Everything raised derives from `Radbas::Mail::Error`:

- `ConnectionError`: socket or TLS failure, timeout or EOF. The client is closed afterwards.
- `ProtocolError`: the server sent something unparseable.
- `AuthenticationError`: login or SASL failure.
- `SMTP::ResponseError`: the server refused a command. `code` and `response` hold the reply, including the enhanced
  status code if there is one.
- `SMTP::RecipientsError`: a `ResponseError` raised when `send` aborts because recipients were refused. `rejected`
  maps each refused address to its reply.
- `IMAP::CommandError`: a tagged NO or BAD. `response` holds the status, response code and text. The session stays
  usable.

Invalid arguments, such as an address containing a line break, raise `ArgumentError` before anything is sent.

The MIME parser never raises: problems are collected in `part.warnings` (see [Messages](messages.md#parsing)).

## Logging

Wire traffic is logged at `debug` level to the `radbas.mail` source, with credentials redacted:

```crystal
Log.setup("radbas.mail", :debug)
```
