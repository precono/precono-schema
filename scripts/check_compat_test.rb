#!/usr/bin/env ruby
# frozen_string_literal: true

# Self-tests for scripts/check_compat.rb.
#
# Builds temporary schema-tree fixtures (manifest.json, schema/, profiles/)
# and runs the checker as a subprocess to verify additive changes are accepted
# and breaking changes are rejected under the PS 0001 change policy.
#
# Stdlib only. Run: ruby scripts/check_compat_test.rb

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

SCRIPT = File.expand_path("check_compat.rb", __dir__)
REPO_ROOT = File.expand_path("..", __dir__)

class Skip < StandardError; end

TESTS = []

def test(name, &block)
  TESTS << [name, block]
end

def skip!(reason)
  raise Skip, reason
end

def assert_equal(expected, actual, message = nil)
  return if expected == actual

  detail = message ? " (#{message})" : ""
  raise "expected #{expected.inspect}, got #{actual.inspect}#{detail}"
end

def assert_includes(haystack, needle, message = nil)
  return if haystack.include?(needle)

  detail = message ? " (#{message})" : ""
  raise "expected output to include #{needle.inspect}#{detail}:\n#{haystack}"
end

def refute_includes(haystack, needle, message = nil)
  return unless haystack.include?(needle)

  detail = message ? " (#{message})" : ""
  raise "expected output not to include #{needle.inspect}#{detail}:\n#{haystack}"
end

def deep_copy(object)
  JSON.parse(JSON.generate(object))
end

def base_tree
  notice = {
    "source" => "example",
    "default_severity" => "info",
    "summary" => "A generic informational diagnostic.",
  }
  invalid = {
    "source" => "example",
    "default_severity" => "error",
    "summary" => "The example library rejected its input.",
  }

  {
    "manifest.json" => {
      "name" => "precono",
      "schema_version" => "0.3.0",
      "schemas" => {
        "diagnostic" => "schema/diagnostic.schema.json",
        "location" => "schema/location.schema.json",
      },
      "vocabulary" => {
        "namespace" => "https://precono.org/ns/0.3#",
        "enums" => "schema/enums.json",
        "dictionary" => "schema/dictionary.json",
      },
      "profiles" => ["profiles/example.json"],
    },
    "schema/diagnostic.schema.json" => {
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "$id" => "https://precono.org/schema/0.3/diagnostic.schema.json",
      "title" => "Precono Diagnostic",
      "type" => "object",
      "required" => %w[code severity message source],
      "additionalProperties" => true,
      "properties" => {
        "schema_version" => {
          "type" => "string",
          "pattern" => "^[0-9]+\\.[0-9]+\\.[0-9]+$",
          "default" => "0.3.0",
        },
        "code" => { "type" => "string", "pattern" => "^[A-Z][A-Z0-9_]*$" },
        "severity" => { "enum" => %w[error warning info hint] },
        "message" => { "type" => "string" },
        "source" => { "type" => "string", "pattern" => "^[a-z][a-z0-9_]*$" },
        "confidence" => { "type" => "number", "minimum" => 0, "maximum" => 1 },
        "location" => { "$ref" => "location.schema.json" },
      },
    },
    "schema/location.schema.json" => {
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "$id" => "https://precono.org/schema/0.3/location.schema.json",
      "title" => "Precono Location",
      "type" => "object",
      "minProperties" => 1,
      "additionalProperties" => true,
      "properties" => {
        "artifact" => { "type" => "string" },
        "range" => {
          "type" => "object",
          "properties" => {
            "start" => { "$ref" => "#/$defs/position" },
            "end" => { "$ref" => "#/$defs/position" },
          },
        },
      },
      "$defs" => {
        "position" => {
          "type" => "object",
          "minProperties" => 1,
          "properties" => {
            "offset" => { "type" => "integer", "minimum" => 0 },
            "line" => { "type" => "integer", "minimum" => 1 },
          },
        },
      },
    },
    "schema/enums.json" => {
      "$id" => "https://precono.org/schema/0.3/enums.json",
      "schema_version" => "0.3.0",
      "enums" => {
        "severity" => { "values" => %w[error warning info hint] },
        "level" => { "values" => %w[trace debug info warn error fatal] },
      },
    },
    "schema/dictionary.json" => {
      "$id" => "https://precono.org/schema/0.3/dictionary.json",
      "schema_version" => "0.3.0",
      "codes" => {
        "EXAMPLE_NOTICE" => notice,
        "EXAMPLE_INPUT_INVALID" => invalid,
      },
    },
    "profiles/example.json" => {
      "profile" => "example",
      "profile_version" => "0.3.0",
      "schema_version" => "0.3.0",
      "source" => "example",
      "codes" => {
        "EXAMPLE_NOTICE" => notice,
        "EXAMPLE_INPUT_INVALID" => invalid,
      },
      "extensions" => {
        "example.run_id" => { "type" => "string", "applies_to" => ["Diagnostic"] },
      },
      "channels" => [
        { "name" => "example.workflow", "level" => "info", "source" => "example" },
      ],
    },
  }
end

def diagnostic(tree)
  tree["schema/diagnostic.schema.json"]
end

def location(tree)
  tree["schema/location.schema.json"]
end

def dictionary(tree)
  tree["schema/dictionary.json"]
end

def profile(tree)
  tree["profiles/example.json"]
end

def replace_defaults(node, version)
  case node
  when Hash
    node.each do |key, value|
      if key == "default" && value.is_a?(String) && value.match?(/\A\d+\.\d+\.\d+\z/)
        node[key] = version
      else
        replace_defaults(value, version)
      end
    end
  when Array
    node.each { |value| replace_defaults(value, version) }
  end
end

# Bump the version consistently across the fixture tree: manifest, schema
# files, vocabulary $ids, defaults, dictionary and profiles.
def set_version(tree, version)
  old_version = tree["manifest.json"]["schema_version"]
  old_mm = old_version.split(".")[0, 2].join(".")
  new_mm = version.split(".")[0, 2].join(".")
  tree["manifest.json"]["schema_version"] = version
  tree["manifest.json"]["vocabulary"]["namespace"] = "https://precono.org/ns/#{new_mm}#"

  tree.each do |path, doc|
    next unless path.start_with?("schema/", "profiles/")

    doc["schema_version"] = version if doc.key?("schema_version")
    doc["profile_version"] = version if doc.key?("profile_version")
    doc["$id"] = doc["$id"].sub("/schema/#{old_mm}/", "/schema/#{new_mm}/") if doc["$id"]
    replace_defaults(doc, version)
  end

  tree
end

def write_tree(dir, tree)
  FileUtils.mkdir_p(dir)
  tree.each do |rel, doc|
    path = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.pretty_generate(doc))
  end
end

def run_checker(old_tree, new_tree)
  Dir.mktmpdir("compat-test-") do |tmp|
    old_dir = File.join(tmp, "old")
    new_dir = File.join(tmp, "new")
    write_tree(old_dir, old_tree)
    write_tree(new_dir, new_tree)
    out, err, status = Open3.capture3(RbConfig.ruby, SCRIPT, old_dir, new_dir)
    return [status.exitstatus, out + err]
  end
end

def check_passes(old_tree, new_tree, *needles)
  status, output = run_checker(old_tree, new_tree)
  assert_equal(0, status, "expected exit 0, got #{status}, output:\n#{output}")
  needles.each { |needle| assert_includes(output, needle) }
end

def check_fails(old_tree, new_tree, *needles)
  status, output = run_checker(old_tree, new_tree)
  assert_equal(1, status, "expected exit 1, got #{status}, output:\n#{output}")
  needles.each { |needle| assert_includes(output, needle) }
end

# --- Transcriptions ------------------------------------------------------

test "identical trees are compatible" do
  old_tree = base_tree
  check_passes(old_tree, deep_copy(old_tree), "compatible (0.3.0 -> 0.3.0)")
end

test "minor bump accepts additive changes" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  diagnostic(new_tree)["properties"]["notes"] = { "type" => "string" }
  diagnostic(new_tree)["properties"]["severity"]["enum"] << "fatal"
  new_tree["schema/enums.json"]["enums"]["severity"]["values"] << "fatal"
  new_code = { "source" => "example", "default_severity" => "info", "summary" => "A new code." }
  dictionary(new_tree)["codes"]["EXAMPLE_NEW_CODE"] = deep_copy(new_code)
  profile(new_tree)["codes"]["EXAMPLE_NEW_CODE"] = deep_copy(new_code)

  check_passes(old_tree, new_tree, "compatible (0.3.0 -> 0.4.0)")
end

test "minor bump accepts a new profile" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  new_tree["profiles/other.json"] = {
    "profile" => "other",
    "profile_version" => "0.4.0",
    "schema_version" => "0.4.0",
    "source" => "other",
  }
  new_tree["manifest.json"]["profiles"] << "profiles/other.json"

  check_passes(old_tree, new_tree, "compatible (0.3.0 -> 0.4.0)")
end

test "removed property is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  diagnostic(new_tree)["properties"].delete("message")

  check_fails(old_tree, new_tree,
              "[removed_property]",
              "schema/diagnostic.schema.json#/properties/message")
end

test "narrowed enum is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  diagnostic(new_tree)["properties"]["severity"]["enum"].delete("hint")

  check_fails(old_tree, new_tree,
              "[removed_enum_value]",
              "schema/diagnostic.schema.json#/properties/severity/enum",
              "\"hint\"")
end

test "removed shared enum value is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  new_tree["schema/enums.json"]["enums"]["level"]["values"].delete("fatal")

  check_fails(old_tree, new_tree,
              "[removed_enum_value]",
              "schema/enums.json#/enums/level/values",
              "\"fatal\"")
end

test "new required property is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  diagnostic(new_tree)["properties"]["notes"] = { "type" => "string" }
  diagnostic(new_tree)["required"] << "notes"

  check_fails(old_tree, new_tree,
              "[new_required]",
              "schema/diagnostic.schema.json#/required/notes")
end

test "changed type is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  diagnostic(new_tree)["properties"]["message"]["type"] = "integer"

  check_fails(old_tree, new_tree,
              "[changed_type]",
              "schema/diagnostic.schema.json#/properties/message/type")
end

test "removed dictionary code is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  dictionary(new_tree)["codes"].delete("EXAMPLE_INPUT_INVALID")
  profile(new_tree)["codes"].delete("EXAMPLE_INPUT_INVALID")

  status, output = run_checker(old_tree, new_tree)
  assert_equal(1, status, "output:\n#{output}")
  assert_includes(output, "[removed_code]")
  assert_includes(output, "schema/dictionary.json#/codes/EXAMPLE_INPUT_INVALID")
  refute_includes(output, "[inconsistent]")
end

test "removed profile code is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  profile(new_tree)["codes"].delete("EXAMPLE_NOTICE")

  check_fails(old_tree, new_tree,
              "[removed_code]",
              "profiles/example.json#/codes/EXAMPLE_NOTICE")
end

test "profile code entry drift from the dictionary is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  profile(new_tree)["codes"]["EXAMPLE_NOTICE"]["summary"] = "Changed only in the profile."

  check_fails(old_tree, new_tree,
              "[inconsistent]",
              "profiles/example.json#/codes/EXAMPLE_NOTICE")
end

test "consistent code entry change is accepted" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  dictionary(new_tree)["codes"]["EXAMPLE_NOTICE"]["summary"] = "Updated summary."
  profile(new_tree)["codes"]["EXAMPLE_NOTICE"]["summary"] = "Updated summary."

  check_passes(old_tree, new_tree, "compatible (0.3.0 -> 0.4.0)")
end

test "inconsistency is rejected even on a major bump" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "1.0.0")
  profile(new_tree)["codes"]["EXAMPLE_NOTICE"]["summary"] = "Changed only in the profile."

  check_fails(old_tree, new_tree, "[inconsistent]")
end

test "major bump allows breaking changes and reports a summary" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "1.0.0")
  diagnostic(new_tree)["properties"].delete("message")
  dictionary(new_tree)["codes"].delete("EXAMPLE_INPUT_INVALID")
  profile(new_tree)["codes"].delete("EXAMPLE_INPUT_INVALID")

  check_passes(old_tree, new_tree,
               "major version bump 0.3.0 -> 1.0.0",
               "breaking change(s) allowed",
               "removed_property: 1",
               "removed_code: 2")
end

test "narrowed pattern is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  diagnostic(new_tree)["properties"]["code"]["pattern"] = "^[A-Z]+$"

  check_fails(old_tree, new_tree,
              "[narrowed_pattern]",
              "schema/diagnostic.schema.json#/properties/code/pattern")
end

test "raised minimum is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  diagnostic(new_tree)["properties"]["confidence"]["minimum"] = 1

  check_fails(old_tree, new_tree,
              "[raised_minimum]",
              "schema/diagnostic.schema.json#/properties/confidence/minimum")
end

test "lowered maximum is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  diagnostic(new_tree)["properties"]["confidence"]["maximum"] = 0

  check_fails(old_tree, new_tree,
              "[lowered_maximum]",
              "schema/diagnostic.schema.json#/properties/confidence/maximum")
end

test "raised minProperties is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  location(new_tree)["minProperties"] = 2

  check_fails(old_tree, new_tree,
              "[raised_minProperties]",
              "schema/location.schema.json#/minProperties")
end

test "changed $ref target is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  diagnostic(new_tree)["properties"]["location"]["$ref"] = "location_v2.schema.json"

  check_fails(old_tree, new_tree,
              "[changed_ref]",
              "schema/diagnostic.schema.json#/properties/location/$ref")
end

test "removed top-level schema is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  new_tree["manifest.json"]["schemas"].delete("location")
  new_tree.delete("schema/location.schema.json")

  check_fails(old_tree, new_tree,
              "[removed_schema]",
              "manifest.json#/schemas/location")
end

test "removed schema file is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  new_tree.delete("schema/location.schema.json")

  check_fails(old_tree, new_tree,
              "[removed_schema]",
              "schema/location.schema.json")
end

test "removed profile is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  new_tree["manifest.json"]["profiles"] = []
  new_tree.delete("profiles/example.json")

  check_fails(old_tree, new_tree,
              "[removed_profile]",
              "profiles/example.json")
end

test "removed extension and channel are rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  profile(new_tree)["extensions"].delete("example.run_id")
  profile(new_tree)["channels"] = []

  check_fails(old_tree, new_tree,
              "[removed_extension]",
              "profiles/example.json#/extensions/example.run_id",
              "[removed_channel]",
              "profiles/example.json#/channels/example.workflow")
end

test "schema_version regression is rejected" do
  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.2.0")

  check_fails(old_tree, new_tree, "[version_downgrade]", "0.3.0", "0.2.0")
end

test "--base HEAD compares the base ref against the working tree" do
  out, err, status = Open3.capture3(RbConfig.ruby, SCRIPT, "--base", "HEAD", "--root", REPO_ROOT)
  assert_equal(0, status.exitstatus, "output:\n#{out}#{err}")
  assert_includes(out, "compatible")
end

test "--base exports a git ref and reports violations" do
  name, _, name_status = Open3.capture3("git", "config", "user.name")
  email, _, email_status = Open3.capture3("git", "config", "user.email")
  unless name_status.success? && email_status.success? && !name.strip.empty? && !email.strip.empty?
    skip!("git user identity is not configured")
  end

  old_tree = base_tree
  new_tree = set_version(deep_copy(old_tree), "0.4.0")
  diagnostic(new_tree)["properties"].delete("message")

  Dir.mktmpdir("compat-base-test-") do |tmp|
    write_tree(tmp, old_tree)
    run_git(tmp, "init", "-q")
    run_git(tmp, "add", "manifest.json", "schema", "profiles")
    run_git(tmp, "-c", "commit.gpgsign=false", "commit", "-q", "-m", "base")
    write_tree(tmp, new_tree)

    out, err, status = Open3.capture3(RbConfig.ruby, SCRIPT, "--base", "HEAD", "--root", tmp)
    output = out + err
    assert_equal(1, status.exitstatus, "output:\n#{output}")
    assert_includes(output, "[removed_property]")
    assert_includes(output, "schema/diagnostic.schema.json#/properties/message")
  end
end

test "usage errors exit 2" do
  _out, err, status = Open3.capture3(RbConfig.ruby, SCRIPT, "only-one-directory")
  assert_equal(2, status.exitstatus)
  assert_includes(err, "expected OLD_DIR NEW_DIR")
end

def run_git(dir, *args)
  out, err, status = Open3.capture3("git", "-C", dir, *args)
  raise "git #{args.join(' ')} failed in #{dir}: #{err}" unless status.success?

  out
end

failures = []
skips = 0
TESTS.each do |name, block|
  block.call
  puts "PASS #{name}"
rescue Skip => e
  skips += 1
  puts "SKIP #{name}: #{e.message}"
rescue StandardError => e
  failures << [name, e]
  puts "FAIL #{name}: #{e.message}"
end

puts "#{TESTS.size - failures.size - skips} passed, #{skips} skipped, #{failures.size} failed"
exit(failures.empty? ? 0 : 1)
