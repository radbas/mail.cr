require "./mime_helper"

include Radbas::Mail

describe MIME::Flowed do
  it "joins flowed lines and keeps fixed ones" do
    MIME::Flowed.decode("Hello \r\nworld.\r\nNext line.\r\n").should eq("Hello world.\nNext line.\n")
  end

  it "deletes the trailing space with DelSp=yes" do
    MIME::Flowed.decode("supercali \nfragilistic\n", delsp: true).should eq("supercalifragilistic\n")
  end

  it "removes space-stuffing" do
    MIME::Flowed.decode("  indented\n From here\n").should eq(" indented\nFrom here\n")
  end

  it "joins only lines of the same quote depth" do
    text = ">> deep \n>> quote\n> shallow \n>shallow 2\n> flowed into a new depth \n>> no\nplain"
    MIME::Flowed.decode(text).should eq(">> deep quote\n> shallow shallow 2\n> flowed into a new depth \n>> no\nplain")
  end

  it "never joins the signature separator" do
    MIME::Flowed.decode("text\n-- \nJohn").should eq("text\n-- \nJohn")
  end

  it "ends a trailing flowed line" do
    MIME::Flowed.decode("end ").should eq("end ")
  end
end
