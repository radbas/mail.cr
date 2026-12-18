# Loads only the foundation layer (Error, Transport, SASL), so module specs can be
# compiled in isolation: `crystal spec spec/smtp`.
require "spec"
require "../../src/radbas-mail/error"
require "../../src/radbas-mail/log"
require "../../src/radbas-mail/transport/**"
require "../../src/radbas-mail/sasl/**"
require "./fake_server"
