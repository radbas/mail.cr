require "./mime_helper"

include Radbas::Mail

private def parse(text)
  MIME::Address.parse_list(text).map { |address| {address.name, address.email} }
end

describe MIME::Address do
  describe ".parse_list" do
    it "parses bare, angle and named addresses" do
      parse("john@example.com, <jane@example.com>, John Doe <john.doe@example.com>").should eq([
        {nil, "john@example.com"}, {nil, "jane@example.com"}, {"John Doe", "john.doe@example.com"},
      ])
    end

    it "parses quoted names with specials and escapes" do
      parse(%("Doe, John" <john@example.com>, "John \\"JD\\" Doe" <jd@example.com>)).should eq([
        {"Doe, John", "john@example.com"}, {"John \"JD\" Doe", "jd@example.com"},
      ])
    end

    it "decodes encoded words, also inside quotes" do
      parse("=?ISO-8859-1?Q?Keld_J=F8rn_Simonsen?= <keld@dkuug.dk>, \"=?UTF-8?Q?J=C3=BCrgen?=\" <j@example.com>").should eq([
        {"Keld Jørn Simonsen", "keld@dkuug.dk"}, {"Jürgen", "j@example.com"},
      ])
    end

    it "uses a comment as the name of a bare address" do
      parse("john@example.com (John Doe), jane@example.com (Jane (the boss) Roe), bob@example.com (Bob \\(QA\\))").should eq([
        {"John Doe", "john@example.com"}, {"Jane (the boss) Roe", "jane@example.com"}, {"Bob (QA)", "bob@example.com"},
      ])
    end

    it "ignores comments next to angle addresses" do
      parse("John Doe (work) <john@example.com>").should eq([{"John Doe", "john@example.com"}])
    end

    it "flattens groups and skips empty ones" do
      parse("Undisclosed recipients:;").should be_empty
      parse("Team: a@example.com, B <b@example.com>;, c@example.com").should eq([
        {nil, "a@example.com"}, {"B", "b@example.com"}, {nil, "c@example.com"},
      ])
    end

    it "accepts missing domains, raw UTF-8, source routes and junk" do
      parse("john, Jürgen <jürgen@example.com>, <@relay.example.com:john@example.com>, ,,").should eq([
        {nil, "john"}, {"Jürgen", "jürgen@example.com"}, {nil, "john@example.com"},
      ])
      parse("John <john@example.com").should eq([{"John", "john@example.com"}])
      parse("").should be_empty
    end

    it "keeps quoted local parts" do
      parse(%("john doe"@example.com)).should eq([{nil, %("john doe"@example.com)}])
    end
  end

  describe "#to_s" do
    it "formats plain, quoted and encoded names" do
      MIME::Address.new("john@example.com").to_s.should eq("john@example.com")
      MIME::Address.new("", "john@example.com").to_s.should eq("john@example.com")
      MIME::Address.new("John Doe", "john@example.com").to_s.should eq("John Doe <john@example.com>")
      MIME::Address.new("Doe, John", "john@example.com").to_s.should eq(%("Doe, John" <john@example.com>))
      MIME::Address.new("John \"JD\" Doe", "john@example.com").to_s.should eq(%("John \\"JD\\" Doe" <john@example.com>))
      MIME::Address.new("Jürgen Doe", "j@example.com").to_s.should eq("=?UTF-8?Q?J=C3=BCrgen?= Doe <j@example.com>")
    end

    it "round-trips through parse" do
      addresses = [
        MIME::Address.new("Doe, Jöhn", "john@example.com"),
        MIME::Address.new("jane@example.com"),
        MIME::Address.new("Ünal (Ops)", "u@example.com"),
      ]
      MIME::Address.parse_list(MIME::Address.format_list(addresses)).should eq(addresses)
    end
  end
end
