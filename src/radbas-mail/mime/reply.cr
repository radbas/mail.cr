require "./builder"

module Radbas::Mail::MIME
  # Subject prefixes of replies (English, German, Scandinavian, Dutch).
  REPLY_PREFIX = /\A\s*(?:(?:re|aw|sv|antw)(?:\[\d+\])?\s*:\s*)+/i

  # Subject prefixes of forwards (English, German, French).
  FORWARD_PREFIX = /\A\s*(?:(?:fwd?|wg|tr)(?:\[\d+\])?\s*:\s*)+/i

  # Most message IDs kept in References: the first one plus the latest ones.
  MAX_REFERENCES = 20

  # Returns a `Builder` pre-filled for a reply to *message*; add From, the body and
  # anything else, then call `Builder#build`.
  #
  # - To: Reply-To, else From (the original To when that is only *me*, as when
  #   replying to one's own sent message).
  # - Cc (with *all*): the original To and Cc.
  # - Addresses in *me* (strings or `Address`es) and duplicates are left out.
  # - Subject: `Re: ` once, replacing existing `Re:`/`RE:`/`AW:` prefixes.
  # - In-Reply-To and References thread the reply (References is trimmed to
  #   `MAX_REFERENCES`, keeping the first ID).
  #
  # ```
  # reply = MIME.reply(original, all: true, me: ["john@example.com"])
  #   .from("John Doe <john@example.com>")
  #   .text("Thanks!")
  #   .build
  # ```
  def self.reply(message : Message, all : Bool = false, me : Enumerable = [] of String) : Builder
    own = me.map { |item| (item.is_a?(Address) ? item.email : item.to_s).downcase }.to_set
    primary = message.reply_to.empty? ? message.from : message.reply_to
    to = without(primary, own)
    to = without(message.to, own) if to.empty?
    builder = Builder.new.to(to).subject(prefix(message.subject, REPLY_PREFIX, "Re: "))
    if all
      taken = to.map(&.email.downcase).to_set
      builder.cc(without(message.to + message.cc, own | taken))
    end
    if id = message.message_id
      builder.in_reply_to(id)
      references = message.references
      references = message.in_reply_to.try { |parent| [parent] } || [] of String if references.empty?
      references = (references + [id]).uniq
      references = references[0, 1] + references[-(MAX_REFERENCES - 1)..] if references.size > MAX_REFERENCES
      builder.references(references)
    end
    builder
  end

  # Yields a `Builder` prepared by `reply(message, all, me)` and returns the built message.
  def self.reply(message : Message, all : Bool = false, me : Enumerable = [] of String, & : Builder ->) : Message
    builder = reply(message, all, me)
    yield builder
    builder.build
  end

  # Returns a `Builder` pre-filled for forwarding *message*: the subject gets one `Fwd: `
  # prefix and the original is attached unchanged as `message/rfc822` (minus Bcc), so
  # all its parts and attachments travel along. Add recipients, From and a text, then
  # call `Builder#build`.
  def self.forward(message : Message) : Builder
    subject = message.subject.try(&.presence) || "Forwarded message"
    filename = "#{subject.gsub(/[\/\\:*?"<>|\x00-\x1F]+/, "_").strip[0, 60]}.eml"
    Builder.new
      .subject(prefix(message.subject, FORWARD_PREFIX, "Fwd: "))
      .attach(filename, message.to_s, content_type: "message/rfc822")
  end

  # Yields a `Builder` prepared by `forward(message)` and returns the built message.
  def self.forward(message : Message, & : Builder ->) : Message
    builder = forward(message)
    yield builder
    builder.build
  end

  private def self.prefix(subject : String?, pattern : Regex, prefix : String) : String
    (prefix + subject.to_s.sub(pattern, "").strip).rstrip
  end

  private def self.without(addresses : Array(Address), emails : Set(String)) : Array(Address)
    addresses.reject { |address| emails.includes?(address.email.downcase) }.uniq!(&.email.downcase)
  end
end
