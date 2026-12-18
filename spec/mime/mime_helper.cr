# Loads only the MIME layer, so its specs compile in isolation: `crystal spec spec/mime`.
require "spec"
require "../../src/radbas-mail/mime/**"

MIME_FIXTURES = "#{__DIR__}/../fixtures/mail"
