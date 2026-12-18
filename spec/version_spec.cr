require "./spec_helper"
require "yaml"

describe "Radbas::Mail::VERSION" do
  it "matches the version in shard.yml" do
    shard = YAML.parse(File.read(Path[__DIR__, "..", "shard.yml"]))
    Radbas::Mail::VERSION.should eq shard["version"].as_s
  end
end
