module Radbas::Mail::MIME
  # Decodes `text/plain; format=flowed` (RFC 3676).
  #
  # `Part#text` applies this automatically when the part's Content-Type says
  # `format=flowed`; call `part.text(flowed: false)` to get the lines as sent.
  module Flowed
    extend self

    # Joins soft-broken lines of *text* (LF or CRLF line endings) into paragraphs.
    #
    # A line ending in a space continues on the next line if that has the same quote
    # depth. Space-stuffing is removed, the signature separator `-- ` is never joined and
    # with *delsp* the trailing space of flowed lines is deleted. Quoted lines are
    # returned with a `> ` style prefix per depth (`>> text`). Output uses LF.
    def decode(text : String, delsp : Bool = false) : String
      output = [] of String
      pending = nil
      pending_depth = 0
      text.split('\n').each do |line|
        line = line.rchop('\r')
        depth = line.size - line.lstrip('>').size
        content = line[depth..]
        content = content[1..] if content.starts_with?(' ')
        flowed = content.ends_with?(' ') && content != "-- "
        content = content[0..-2] if flowed && delsp
        if pending && depth != pending_depth
          output << quote(pending, pending_depth)
          pending = nil
        end
        pending = pending ? pending + content : content
        pending_depth = depth
        unless flowed
          output << quote(pending, depth)
          pending = nil
        end
      end
      output << quote(pending, pending_depth) if pending
      output.join('\n')
    end

    private def quote(content : String, depth : Int32) : String
      return content if depth == 0
      content.empty? ? ">" * depth : "#{">" * depth} #{content}"
    end
  end
end
