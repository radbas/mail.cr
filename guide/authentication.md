# Authentication

Both clients authenticate with a `SASL::Mechanism`:

```crystal
smtp.authenticate(SASL::Plain.new("john@example.com", "secret"))
imap.authenticate(SASL::XOAuth2.new("john@example.com", access_token))
```

| Mechanism                                    | Use                                            |
|----------------------------------------------|------------------------------------------------|
| `SASL::Plain.new(username, password)`        | The default for password logins over TLS.      |
| `SASL::Login.new(username, password)`        | Servers that only offer the legacy LOGIN.      |
| `SASL::XOAuth2.new(username, token)`         | OAuth 2.0 with Gmail and Microsoft 365.        |
| `SASL::OAuthBearer.new(username, token)`     | OAuth 2.0 per RFC 7628; also takes `host:` and `port:`. |

`Plain` also accepts an authorization identity as third argument.

Check what the server offers with `smtp.auth_mechanisms` or `imap.capable?("AUTH=XOAUTH2")`. IMAP also has a plain
`login(username, password)`, which raises if the server disables it.

A rejected login raises `AuthenticationError`. Credentials are redacted in the log.

Obtaining and refreshing OAuth tokens is up to the application.

## Custom mechanisms

Subclass `SASL::Mechanism` and implement `name` and `respond(challenge)`, plus `initial_response` if the mechanism
sends one. Challenges and responses are plain strings; the clients do the Base64 framing.
