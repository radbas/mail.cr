require "./imap_helper"

describe IMAP::Namespaces do
  it "parses NAMESPACE" do
    response = parse_response(%(* NAMESPACE (("" "/")("#mh/" "/")) NIL (("#shared/" "/"))\r\n)).as(IMAP::Untagged)
    namespaces = IMAP::Namespaces.from(response)
    namespaces.personal.should eq([IMAP::Namespace.new("", "/"), IMAP::Namespace.new("#mh/", "/")])
    namespaces.other.should be_empty
    namespaces.shared.first.prefix.should eq("#shared/")
  end
end
