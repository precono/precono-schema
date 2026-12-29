#!/usr/bin/env ruby
# frozen_string_literal: true

# Schema compatibility checker enforcing the PS 0001 additive change policy.
#
# Usage:
#   ruby scripts/check_compat.rb OLD_DIR NEW_DIR
#   ruby scripts/check_compat.rb --base <git-ref> [--root DIR]
#
# Compares two Precono schema trees (manifest.json, schema/, profiles/) and
# checks the change against the policy in PS 0001 "Versioning":
#
#   * same major version (minor/patch bump): only additive changes are
#     allowed; every breaking change is reported with its schema path;
#   * major version bump: breaking changes are allowed and summarised;
#   * profiles/dictionary: new codes are additive, a removed code requires a
#     major bump, and every profile code entry must stay consistent with the
#     shared dictionary entry;
#   * a schema_version regression is always rejected.
#
# With --base <git-ref> the base tree is exported with `git archive` into a
# temporary directory and compared against the working tree rooted at --root
# (default: the repository containing this script).
#
# Stdlib only (json, open3, tmpdir, fileutils). Exit status:
#   0 compatible, 1 policy violations (or inconsistent tree), 2 usage/error.

require "json"
require "open3"
require "tmpdir"
require "fileutils"

module PreconoCompat
  SEMVER = /\A(\d+)\.(\d+)\.(\d+)\z/

  USAGE = <<~TEXT
    Usage:
      ruby scripts/check_compat.rb OLD_DIR NEW_DIR
      ruby scripts/check_compat.rb --base <git-ref> [--root DIR]

    Modes:
      OLD_DIR NEW_DIR        compare two checked-out schema trees
      --base <git-ref>       export <git-ref> with `git archive` and compare
                             it against the working tree (e.g. --base origin/main)
      --root DIR             repository root for --base (default: this repo)

    Exit status: 0 compatible, 1 policy violations, 2 usage/runtime error.
  TEXT

  class Error < StandardError; end

  Violation = Struct.new(:category, :path, :message, keyword_init: true)

  class Checker
    attr_reader :breaking, :errors, :old_version, :new_version

    LOWER_BOUNDS = {
      "minimum" => "raised_minimum",
      "minLength" => "raised_minLength",
      "minProperties" => "raised_minProperties",
      "minItems" => "raised_minItems",
    }.freeze

    UPPER_BOUNDS = {
      "maximum" => "lowered_maximum",
      "maxLength" => "lowered_maxLength",
      "maxProperties" => "lowered_maxProperties",
      "maxItems" => "lowered_maxItems",
    }.freeze

    # Keywords compared conservatively: adding or altering one is breaking;
    # removing the constraint relaxes the schema and is allowed.
    CONSERVATIVE_KEYWORDS = %w[
      allOf anyOf oneOf not if then else dependentRequired dependentSchemas
      propertyNames contains prefixItems patternProperties minContains maxContains
    ].freeze

    def initialize(old_dir, new_dir)
      @old_dir = File.expand_path(old_dir)
      @new_dir = File.expand_path(new_dir)
      @breaking = []
      @errors = []
      @json_cache = {}
      @major_bump = false
    end

    def run
      @old_manifest = load_manifest(@old_dir, "OLD")
      @new_manifest = load_manifest(@new_dir, "NEW")
      check_versions
      compare_manifest_schemas
      compare_enums
      compare_dictionary
      compare_profiles
      check_profile_dictionary_consistency
      self
    end

    def major_bump?
      @major_bump
    end

    private

    # --- Helpers ---------------------------------------------------------

    def add_breaking(category, path, message)
      @breaking << Violation.new(category: category, path: path, message: message)
    end

    def add_error(category, path, message)
      @errors << Violation.new(category: category, path: path, message: message)
    end

    # Renders a violation path: "file" at the document root, "file#/pointer"
    # for a nested schema location.
    def path_of(file, pointer)
      pointer.nil? || pointer.empty? ? file : "#{file}##{pointer}"
    end

    def esc(token)
      token.to_s.gsub("~", "~0").gsub("/", "~1")
    end

    def parse_semver(version, label)
      match = SEMVER.match(version.to_s)
      raise Error, "#{label} schema_version is not SemVer: #{version.inspect}" unless match

      [match[1].to_i, match[2].to_i, match[3].to_i]
    end

    def load_manifest(dir, label)
      path = File.join(dir, "manifest.json")
      unless File.file?(path)
        raise Error, "#{label} tree has no manifest.json: #{dir}"
      end

      doc = JSON.parse(File.read(path))
      raise Error, "#{label} manifest.json is not a JSON object: #{path}" unless doc.is_a?(Hash)

      doc
    rescue JSON::ParserError => e
      raise Error, "invalid JSON in #{label} #{path}: #{e.message}"
    end

    def load_tree_json(dir, rel)
      key = [dir, rel]
      return @json_cache[key] if @json_cache.key?(key)

      path = File.join(dir, rel)
      unless File.file?(path)
        add_error("missing_file", rel, "file #{rel.inspect} is missing")
        @json_cache[key] = nil
        return nil
      end

      @json_cache[key] = JSON.parse(File.read(path))
    rescue JSON::ParserError => e
      add_error("invalid_json", rel, "invalid JSON: #{e.message}")
      @json_cache[key] = nil
      nil
    end

    # --- Version ---------------------------------------------------------

    def check_versions
      @old_version = @old_manifest["schema_version"].to_s
      @new_version = @new_manifest["schema_version"].to_s
      old_v = parse_semver(@old_version, "OLD")
      new_v = parse_semver(@new_version, "NEW")
      @major_bump = new_v[0] > old_v[0]

      return unless (new_v <=> old_v).negative?

      add_breaking("version_downgrade", "manifest.json#/schema_version",
                   "schema_version regressed from #{@old_version} to #{@new_version}")
    end

    # --- Manifest schemas ------------------------------------------------

    def compare_manifest_schemas
      old_schemas = @old_manifest["schemas"].is_a?(Hash) ? @old_manifest["schemas"] : {}
      new_schemas = @new_manifest["schemas"].is_a?(Hash) ? @new_manifest["schemas"] : {}

      old_schemas.each do |name, old_rel|
        unless new_schemas.key?(name)
          add_breaking("removed_schema", "manifest.json#/schemas/#{esc(name)}",
                       "schema #{name.inspect} removed")
          next
        end

        new_rel = new_schemas[name]
        if new_rel != old_rel
          add_breaking("renamed_schema", "manifest.json#/schemas/#{esc(name)}",
                       "schema #{name.inspect} path changed from #{old_rel.inspect} to #{new_rel.inspect}")
          next
        end

        unless File.file?(File.join(@new_dir, new_rel))
          add_breaking("removed_schema", old_rel, "schema file removed")
          next
        end

        old_doc = load_tree_json(@old_dir, old_rel)
        new_doc = load_tree_json(@new_dir, new_rel)
        next if old_doc.nil? || new_doc.nil?

        compare_schema(old_doc, new_doc, old_rel, "")
      end
    end

    # --- Shared enums ----------------------------------------------------

    def compare_enums
      old_rel = @old_manifest.dig("vocabulary", "enums")
      return if old_rel.nil?

      new_rel = @new_manifest.dig("vocabulary", "enums")
      if new_rel.nil? || !File.file?(File.join(@new_dir, new_rel))
        add_breaking("removed_schema", old_rel, "enums file removed")
        return
      end
      if new_rel != old_rel
        add_breaking("renamed_schema", "manifest.json#/vocabulary/enums",
                     "enums path changed from #{old_rel.inspect} to #{new_rel.inspect}")
        return
      end

      old_doc = load_tree_json(@old_dir, old_rel)
      new_doc = load_tree_json(@new_dir, new_rel)
      return unless old_doc.is_a?(Hash) && new_doc.is_a?(Hash)

      old_enums = old_doc["enums"].is_a?(Hash) ? old_doc["enums"] : {}
      new_enums = new_doc["enums"].is_a?(Hash) ? new_doc["enums"] : {}

      old_enums.each do |name, definition|
        unless new_enums.key?(name)
          add_breaking("removed_enum", path_of(new_rel, "/enums/#{esc(name)}"),
                       "enum #{name.inspect} removed")
          next
        end

        old_values = definition.is_a?(Hash) ? Array(definition["values"]) : []
        new_definition = new_enums[name]
        new_values = new_definition.is_a?(Hash) ? Array(new_definition["values"]) : []
        (old_values - new_values).each do |value|
          add_breaking("removed_enum_value", path_of(new_rel, "/enums/#{esc(name)}/values"),
                       "enum value #{value.inspect} removed from #{name.inspect}")
        end
      end
    end

    # --- Dictionary ------------------------------------------------------

    def compare_dictionary
      old_rel = @old_manifest.dig("vocabulary", "dictionary")
      return if old_rel.nil?

      new_rel = @new_manifest.dig("vocabulary", "dictionary")
      if new_rel.nil? || !File.file?(File.join(@new_dir, new_rel))
        add_breaking("removed_schema", old_rel, "dictionary file removed")
        return
      end
      if new_rel != old_rel
        add_breaking("renamed_schema", "manifest.json#/vocabulary/dictionary",
                     "dictionary path changed from #{old_rel.inspect} to #{new_rel.inspect}")
        return
      end

      old_doc = load_tree_json(@old_dir, old_rel)
      new_doc = load_tree_json(@new_dir, new_rel)
      return unless old_doc.is_a?(Hash) && new_doc.is_a?(Hash)

      old_codes = old_doc["codes"].is_a?(Hash) ? old_doc["codes"] : {}
      new_codes = new_doc["codes"].is_a?(Hash) ? new_doc["codes"] : {}

      (old_codes.keys - new_codes.keys).sort.each do |code|
        add_breaking("removed_code", path_of(new_rel, "/codes/#{esc(code)}"),
                     "diagnostic code #{code.inspect} removed")
      end
    end

    # --- Profiles --------------------------------------------------------

    def compare_profiles
      old_profiles = Array(@old_manifest["profiles"])
      new_profiles = Array(@new_manifest["profiles"])
      new_set = new_profiles.to_h { |rel| [rel, true] }

      old_profiles.each do |rel|
        unless new_set[rel]
          add_breaking("removed_profile", rel,
                       "profile #{File.basename(rel, '.json').inspect} removed")
          next
        end
        unless File.file?(File.join(@new_dir, rel))
          add_breaking("removed_profile", rel,
                       "profile #{File.basename(rel, '.json').inspect} removed")
          next
        end

        old_profile = load_tree_json(@old_dir, rel)
        new_profile = load_tree_json(@new_dir, rel)
        next unless old_profile.is_a?(Hash) && new_profile.is_a?(Hash)

        compare_profile(old_profile, new_profile, rel)
      end
    end

    def compare_profile(old_profile, new_profile, rel)
      old_codes = old_profile["codes"].is_a?(Hash) ? old_profile["codes"] : {}
      new_codes = new_profile["codes"].is_a?(Hash) ? new_profile["codes"] : {}
      (old_codes.keys - new_codes.keys).sort.each do |code|
        add_breaking("removed_code", path_of(rel, "/codes/#{esc(code)}"),
                     "profile code #{code.inspect} removed")
      end

      old_ext = old_profile["extensions"].is_a?(Hash) ? old_profile["extensions"] : {}
      new_ext = new_profile["extensions"].is_a?(Hash) ? new_profile["extensions"] : {}
      (old_ext.keys - new_ext.keys).sort.each do |key|
        add_breaking("removed_extension", path_of(rel, "/extensions/#{esc(key)}"),
                     "extension #{key.inspect} removed")
      end
      (old_ext.keys & new_ext.keys).each do |key|
        old_def = old_ext[key]
        new_def = new_ext[key]
        next unless old_def.is_a?(Hash) && new_def.is_a?(Hash)

        next if old_def["type"] == new_def["type"]

        add_breaking("changed_type", path_of(rel, "/extensions/#{esc(key)}/type"),
                     "extension #{key.inspect} type changed from #{old_def['type'].inspect} to #{new_def['type'].inspect}")
      end

      old_channels = Array(old_profile["channels"]).select do |channel|
        channel.is_a?(Hash) && channel["name"].is_a?(String)
      end
      new_channels = Array(new_profile["channels"]).select do |channel|
        channel.is_a?(Hash) && channel["name"].is_a?(String)
      end
      new_channel_names = new_channels.map { |channel| channel["name"] }
      old_channels.each do |channel|
        name = channel["name"]
        next if new_channel_names.include?(name)

        add_breaking("removed_channel", path_of(rel, "/channels/#{esc(name)}"),
                     "channel #{name.inspect} removed")
      end
    end

    def check_profile_dictionary_consistency
      dict_rel = @new_manifest.dig("vocabulary", "dictionary")
      dict_codes = {}
      if dict_rel && File.file?(File.join(@new_dir, dict_rel))
        dict_doc = load_tree_json(@new_dir, dict_rel)
        if dict_doc.is_a?(Hash) && dict_doc["codes"].is_a?(Hash)
          dict_codes = dict_doc["codes"]
        end
      end

      Array(@new_manifest["profiles"]).each do |rel|
        next unless File.file?(File.join(@new_dir, rel))

        profile = load_tree_json(@new_dir, rel)
        next unless profile.is_a?(Hash)
        codes = profile["codes"]
        next unless codes.is_a?(Hash)

        codes.each do |code, entry|
          dictionary_entry = dict_codes[code]
          if dictionary_entry.nil?
            add_error("inconsistent", path_of(rel, "/codes/#{esc(code)}"),
                      "profile code #{code.inspect} is not declared in the dictionary")
          elsif dictionary_entry != entry
            add_error("inconsistent", path_of(rel, "/codes/#{esc(code)}"),
                      "profile code #{code.inspect} does not match the dictionary entry")
          end
        end
      end
    end

    # --- Schema comparison -----------------------------------------------

    def compare_schema(old_schema, new_schema, file, pointer)
      unless old_schema.is_a?(Hash) && new_schema.is_a?(Hash)
        return if old_schema == new_schema

        if old_schema == true
          add_breaking("schema_changed", path_of(file, pointer),
                       "schema narrowed (was true, now #{new_schema.inspect})")
        elsif new_schema == true
          # Widened to accept anything: additive.
          nil
        else
          add_breaking("schema_changed", path_of(file, pointer),
                       "schema changed from #{old_schema.inspect} to #{new_schema.inspect}")
        end
        return
      end

      compare_ref(old_schema, new_schema, file, pointer)
      compare_type(old_schema, new_schema, file, pointer)
      compare_enum(old_schema, new_schema, file, pointer)
      compare_pattern(old_schema, new_schema, file, pointer)
      compare_bounds(old_schema, new_schema, file, pointer, LOWER_BOUNDS, :lower)
      compare_bounds(old_schema, new_schema, file, pointer, UPPER_BOUNDS, :upper)
      compare_required(old_schema, new_schema, file, pointer)
      compare_properties(old_schema, new_schema, file, pointer)
      compare_defs(old_schema, new_schema, file, pointer)
      compare_items(old_schema, new_schema, file, pointer)
      compare_additional_properties(old_schema, new_schema, file, pointer)
      compare_format(old_schema, new_schema, file, pointer)
      compare_const(old_schema, new_schema, file, pointer)
      compare_unique_items(old_schema, new_schema, file, pointer)
      compare_multiple_of(old_schema, new_schema, file, pointer)
      compare_conservative_keywords(old_schema, new_schema, file, pointer)
    end

    def compare_ref(old_schema, new_schema, file, pointer)
      old_ref = old_schema["$ref"]
      new_ref = new_schema["$ref"]
      return if old_ref == new_ref

      path = path_of(file, "#{pointer}/$ref")
      if old_ref.nil?
        add_breaking("changed_ref", path, "$ref added: #{new_ref.inspect}")
      elsif new_ref.nil?
        add_breaking("changed_ref", path, "$ref removed (was #{old_ref.inspect})")
      else
        add_breaking("changed_ref", path,
                     "$ref target changed from #{old_ref.inspect} to #{new_ref.inspect}")
      end
    end

    def compare_type(old_schema, new_schema, file, pointer)
      old_has = old_schema.key?("type")
      new_has = new_schema.key?("type")
      return if !old_has && !new_has
      return if old_has && !new_has # unconstrained: relaxed

      path = path_of(file, "#{pointer}/type")
      unless old_has
        add_breaking("changed_type", path,
                     "type constraint added: #{new_schema['type'].inspect}")
        return
      end

      old_types = Array(old_schema["type"]).map(&:to_s).uniq.sort
      new_types = Array(new_schema["type"]).map(&:to_s).uniq.sort
      return if old_types == new_types

      add_breaking("changed_type", path,
                   "type changed from #{old_schema['type'].inspect} to #{new_schema['type'].inspect}")
    end

    def compare_enum(old_schema, new_schema, file, pointer)
      old_enum = old_schema["enum"]
      new_enum = new_schema["enum"]
      return if old_enum.nil? && new_enum.nil?

      path = path_of(file, "#{pointer}/enum")
      if old_enum.nil?
        add_breaking("narrowed_enum", path, "enum constraint added: #{new_enum.inspect}")
        return
      end
      return if new_enum.nil? # constraint removed: relaxed

      old_values = old_enum.is_a?(Array) ? old_enum : Array(old_enum)
      new_values = new_enum.is_a?(Array) ? new_enum : Array(new_enum)
      (old_values - new_values).each do |value|
        add_breaking("removed_enum_value", path, "enum value #{value.inspect} removed")
      end
    end

    def compare_pattern(old_schema, new_schema, file, pointer)
      old_pattern = old_schema["pattern"]
      new_pattern = new_schema["pattern"]
      return if old_pattern == new_pattern
      return if new_pattern.nil? # pattern removed: relaxed

      path = path_of(file, "#{pointer}/pattern")
      if old_pattern.nil?
        add_breaking("narrowed_pattern", path, "pattern added: #{new_pattern.inspect}")
      else
        add_breaking("narrowed_pattern", path,
                     "pattern changed from #{old_pattern.inspect} to #{new_pattern.inspect}")
      end
    end

    def compare_bounds(old_schema, new_schema, file, pointer, keywords, direction)
      keywords.each do |keyword, category|
        old_value = old_schema[keyword]
        new_value = new_schema[keyword]
        next if old_value == new_value
        next if new_value.nil? # restriction removed: relaxed

        path = path_of(file, "#{pointer}/#{keyword}")
        if old_value.nil?
          add_breaking(category, path, "#{keyword} restriction added: #{new_value.inspect}")
          next
        end
        unless old_value.is_a?(Numeric) && new_value.is_a?(Numeric)
          add_breaking(category, path,
                       "#{keyword} changed from #{old_value.inspect} to #{new_value.inspect}")
          next
        end

        narrowing = direction == :lower ? new_value > old_value : new_value < old_value
        next unless narrowing

        verb = direction == :lower ? "raised" : "lowered"
        add_breaking(category, path, "#{keyword} #{verb} from #{old_value} to #{new_value}")
      end
    end

    def compare_required(old_schema, new_schema, file, pointer)
      old_required = Array(old_schema["required"])
      new_required = Array(new_schema["required"])
      (new_required - old_required).each do |prop|
        add_breaking("new_required", path_of(file, "#{pointer}/required/#{esc(prop)}"),
                     "new required property #{prop.inspect}")
      end
    end

    def compare_properties(old_schema, new_schema, file, pointer)
      old_props = old_schema["properties"]
      return unless old_props.is_a?(Hash)

      new_props = new_schema["properties"]
      unless new_props.is_a?(Hash)
        old_props.each_key do |prop|
          add_breaking("removed_property", path_of(file, "#{pointer}/properties/#{esc(prop)}"),
                       "property #{prop.inspect} removed")
        end
        return
      end

      (old_props.keys - new_props.keys).sort.each do |prop|
        add_breaking("removed_property", path_of(file, "#{pointer}/properties/#{esc(prop)}"),
                     "property #{prop.inspect} removed")
      end
      (old_props.keys & new_props.keys).each do |prop|
        compare_schema(old_props[prop], new_props[prop], file,
                       "#{pointer}/properties/#{esc(prop)}")
      end
    end

    def compare_defs(old_schema, new_schema, file, pointer)
      %w[$defs definitions].each do |keyword|
        old_defs = old_schema[keyword]
        next unless old_defs.is_a?(Hash)

        new_defs = new_schema[keyword]
        unless new_defs.is_a?(Hash)
          old_defs.each_key do |name|
            add_breaking("removed_definition",
                         path_of(file, "#{pointer}/#{keyword}/#{esc(name)}"),
                         "definition #{name.inspect} removed")
          end
          next
        end

        (old_defs.keys - new_defs.keys).sort.each do |name|
          add_breaking("removed_definition",
                       path_of(file, "#{pointer}/#{keyword}/#{esc(name)}"),
                       "definition #{name.inspect} removed")
        end
        (old_defs.keys & new_defs.keys).each do |name|
          compare_schema(old_defs[name], new_defs[name], file,
                         "#{pointer}/#{keyword}/#{esc(name)}")
        end
      end
    end

    def compare_items(old_schema, new_schema, file, pointer)
      old_items = old_schema["items"]
      new_items = new_schema["items"]
      return if old_items.nil? && new_items.nil?

      path = path_of(file, "#{pointer}/items")
      if old_items.nil?
        return if new_items == true || new_items == {}

        add_breaking("narrowed_items", path, "items constraint added: #{new_items.inspect}")
        return
      end
      return if new_items.nil? # constraint removed: relaxed

      if old_items.is_a?(Hash) && new_items.is_a?(Hash)
        compare_schema(old_items, new_items, file, "#{pointer}/items")
      elsif old_items != new_items
        add_breaking("schema_changed", path,
                     "items changed from #{old_items.inspect} to #{new_items.inspect}")
      end
    end

    def compare_additional_properties(old_schema, new_schema, file, pointer)
      old_value = old_schema.key?("additionalProperties") ? old_schema["additionalProperties"] : true
      new_value = new_schema.key?("additionalProperties") ? new_schema["additionalProperties"] : true
      return if old_value == new_value
      return if new_value == true # relaxed
      return if old_value == false # false -> schema or true: relaxed

      path = path_of(file, "#{pointer}/additionalProperties")
      if old_value == true
        add_breaking("narrowed_additional_properties", path,
                     "additionalProperties narrowed from true to #{new_value.inspect}")
      elsif new_value == false
        add_breaking("narrowed_additional_properties", path,
                     "additionalProperties narrowed from #{old_value.inspect} to false")
      elsif old_value.is_a?(Hash) && new_value.is_a?(Hash)
        compare_schema(old_value, new_value, file, "#{pointer}/additionalProperties")
      else
        add_breaking("narrowed_additional_properties", path,
                     "additionalProperties changed from #{old_value.inspect} to #{new_value.inspect}")
      end
    end

    def compare_format(old_schema, new_schema, file, pointer)
      old_format = old_schema["format"]
      new_format = new_schema["format"]
      return if old_format == new_format
      return if new_format.nil? # format removed: relaxed

      path = path_of(file, "#{pointer}/format")
      if old_format.nil?
        add_breaking("narrowed_format", path, "format constraint added: #{new_format.inspect}")
      else
        add_breaking("narrowed_format", path,
                     "format changed from #{old_format.inspect} to #{new_format.inspect}")
      end
    end

    def compare_const(old_schema, new_schema, file, pointer)
      old_has = old_schema.key?("const")
      new_has = new_schema.key?("const")
      return if old_has == new_has && old_schema["const"] == new_schema["const"]
      return if old_has && !new_has # constraint removed: relaxed

      add_breaking("changed_const", path_of(file, "#{pointer}/const"),
                   "const changed from #{old_schema['const'].inspect} to #{new_schema['const'].inspect}")
    end

    def compare_unique_items(old_schema, new_schema, file, pointer)
      old_unique = old_schema["uniqueItems"] == true
      new_unique = new_schema["uniqueItems"] == true
      return unless new_unique && !old_unique

      add_breaking("narrowed_unique_items", path_of(file, "#{pointer}/uniqueItems"),
                   "uniqueItems constraint added")
    end

    def compare_multiple_of(old_schema, new_schema, file, pointer)
      old_value = old_schema["multipleOf"]
      new_value = new_schema["multipleOf"]
      return if old_value == new_value || new_value.nil?

      add_breaking("narrowed_multiple_of", path_of(file, "#{pointer}/multipleOf"),
                   "multipleOf changed from #{old_value.inspect} to #{new_value.inspect}")
    end

    def compare_conservative_keywords(old_schema, new_schema, file, pointer)
      CONSERVATIVE_KEYWORDS.each do |keyword|
        next if old_schema[keyword] == new_schema[keyword]
        next if new_schema[keyword].nil? && !old_schema[keyword].nil? # removed: relaxed

        add_breaking("schema_changed", path_of(file, "#{pointer}/#{keyword}"),
                     "#{keyword} changed")
      end
    end
  end

  module CLI
    module_function

    def run(argv)
      options = parse(argv)
      return 0 if options[:help]

      if options[:base]
        root = File.expand_path(options[:root] || default_root)
        raise Error, "not a directory: #{root}" unless File.directory?(root)

        Dir.mktmpdir("precono-compat-") do |tmp|
          base_dir = File.join(tmp, "base")
          Dir.mkdir(base_dir)
          export_ref(root, options[:base], base_dir)
          return report(Checker.new(base_dir, root).run)
        end
      end

      [options[:old_dir], options[:new_dir]].each do |dir|
        raise Error, "not a directory: #{dir}" unless File.directory?(dir)
      end
      report(Checker.new(options[:old_dir], options[:new_dir]).run)
    rescue Error => e
      warn "check_compat: #{e.message}"
      2
    end

    def parse(argv)
      args = argv.dup
      base = nil
      root = nil
      positional = []

      until args.empty?
        arg = args.shift
        case arg
        when "--base"
          base = args.shift
          raise Error, "--base requires a git ref" if base.nil? || base.empty?
        when /\A--base=(.+)\z/
          base = Regexp.last_match(1)
        when "--root"
          root = args.shift
          raise Error, "--root requires a directory" if root.nil? || root.empty?
        when /\A--root=(.+)\z/
          root = Regexp.last_match(1)
        when "-h", "--help"
          puts USAGE
          return { help: true }
        else
          raise Error, "unknown option #{arg}" if arg.start_with?("-")

          positional << arg
        end
      end

      if base
        unless positional.empty?
          raise Error, "positional directories are not allowed with --base"
        end

        { base: base, root: root }
      else
        raise Error, "--root requires --base" if root
        unless positional.length == 2
          raise Error, "expected OLD_DIR NEW_DIR or --base <git-ref>\n\n#{USAGE}"
        end

        { old_dir: positional[0], new_dir: positional[1] }
      end
    end

    def default_root
      File.expand_path("..", __dir__)
    end

    def export_ref(root, ref, dest)
      archive = File.join(File.dirname(dest), "base.tar")
      _out, err, status = Open3.capture3("git", "-C", root, "archive", "--format=tar", "-o", archive, ref)
      raise Error, "git archive #{ref} failed: #{err.strip}" unless status.success?

      _out, err, status = Open3.capture3("tar", "-xf", archive, "-C", dest)
      raise Error, "tar extraction failed: #{err.strip}" unless status.success?
    end

    def report(checker)
      if checker.errors.any?
        puts "precono schema compatibility: #{checker.errors.size} problem(s) for version #{checker.old_version} -> #{checker.new_version}"
        checker.errors.each { |v| puts "  - [#{v.category}] #{v.path}: #{v.message}" }
        checker.breaking.each { |v| puts "  - [#{v.category}] #{v.path}: #{v.message}" }
        return 1
      end

      if checker.major_bump?
        if checker.breaking.empty?
          puts "precono schema compatibility: major version bump #{checker.old_version} -> #{checker.new_version}; no breaking changes"
        else
          counts = checker.breaking.group_by(&:category).transform_values(&:size)
          detail = counts.sort.map { |category, count| "#{category}: #{count}" }.join(", ")
          puts "precono schema compatibility: major version bump #{checker.old_version} -> #{checker.new_version}; " \
               "#{checker.breaking.size} breaking change(s) allowed (#{detail})"
        end
        return 0
      end

      if checker.breaking.any?
        puts "precono schema compatibility: #{checker.breaking.size} breaking change(s) for version #{checker.old_version} -> #{checker.new_version}"
        checker.breaking.each { |v| puts "  - [#{v.category}] #{v.path}: #{v.message}" }
        return 1
      end

      puts "precono schema compatibility: compatible (#{checker.old_version} -> #{checker.new_version})"
      0
    end
  end
end

exit PreconoCompat::CLI.run(ARGV) if $PROGRAM_NAME == __FILE__
