require "../support/foundation_helper"

include Radbas::Mail

describe SASL::Plain do
  it "builds the RFC 4616 message" do
    m = SASL::Plain.new("tim", "tanstaaftanstaaf")
    m.name.should eq("PLAIN")
    m.initial_response.should eq("\0tim\0tanstaaftanstaaf")
    m.respond("").should eq("\0tim\0tanstaaftanstaaf")
  end

  it "includes an authorization identity" do
    plain = SASL::Plain.new(
      "Kurt",
      "xipj3plmq",
      "Ursel",
    )
    plain.initial_response.should eq("Ursel\0Kurt\0xipj3plmq")
  end
end

describe SASL::Login do
  it "answers username, then password" do
    m = SASL::Login.new("john", "secret")
    m.name.should eq("LOGIN")
    m.initial_response.should be_nil
    m.respond("Username:").should eq("john")
    m.respond("Password:").should eq("secret")
    m.respond("").should eq("")
  end
end

describe SASL::XOAuth2 do
  it "builds the initial client response" do
    m = SASL::XOAuth2.new("john@example.com", "ya29.token")
    m.name.should eq("XOAUTH2")
    m.initial_response.should eq("user=john@example.com\x01auth=Bearer ya29.token\x01\x01")
    m.respond(%({"status":"401"})).should eq("")
  end
end

describe SASL::OAuthBearer do
  it "builds the RFC 7628 initial client response" do
    m = SASL::OAuthBearer.new(
      "user@example.com",
      "vF9dft4qmT",
      "server.example.com",
      143,
    )
    m.name.should eq("OAUTHBEARER")
    expected = "n,a=user@example.com,\x01host=server.example.com\x01port=143\x01auth=Bearer vF9dft4qmT\x01\x01"
    m.initial_response.should eq(expected)
  end

  it "escapes the authzid and omits host/port when absent" do
    SASL::OAuthBearer.new("a=b,c", "t").initial_response.should eq("n,a=a=3Db=2Cc,\x01auth=Bearer t\x01\x01")
  end

  it "answers an error challenge with %x01" do
    SASL::OAuthBearer.new("u", "t").respond(%({"status":"invalid_token"})).should eq("\x01")
  end
end
