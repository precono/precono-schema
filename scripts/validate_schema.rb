#!/usr/bin/env ruby
# frozen_string_literal: true

# Validates the Precono schema repository:
#
#   * manifest.json points at well-formed JSON Schema (draft 2020-12) files
#   * every schema `enum` for severity / level / status matches schema/enums.json
#   * schema/dictionary.json conforms to schema/dictionary.schema.json and every
#     code is namespaced to the source that owns it
#   * every profile fragment conforms to schema/profile.schema.json and passes
#     the namespace ownership lint rules
#   * every profile's code entries match the shared dictionary entry-for-entry
#
# Usage: ruby scripts/validate_schema.rb
# Stdlib only (json). Exit status 0 when valid, 1 otherwise.

require "json"

module SchemaCheck
  ROOT = File.expand_path("..", __dir__)
  SEMVER = /\A[0-9]+\.[0-9]+\.[0-9]+\z/
  DATE_TIME = /\A\d{4}-\d{2}-\d{2}[Tt]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:[Zz]|[+-]\d{2}:\d{2})\z/

  # Minimal JSON Schema (2020-12) validator covering the keyword subset used by
  # Precono schemas: $ref (file), type, required, properties,
  # additionalProperties, items, enum, pattern, minLength, minimum, maximum,
  # minProperties, format (date-time).
  class SubsetValidator
    def initialize(schema_dir)
      @schema_dir = schema_dir
      @cache = {}
    end

    # Returns an array of [pointer, keyword] pairs. A `$ref` either points into
    # the root document (`#/$defs/...`, resolved as a JSON Pointer) or at a
    # sibling schema file.
    def validate(schema, value, pointer = "", root = nil)
      errors = []
      return errors if schema == true || schema.nil?

      if schema["$ref"]
        ref = schema["$ref"]
        if ref.start_with?("#")
          return validate(resolve_fragment(root, ref), value, pointer, root)
        end

        loaded = load_ref(ref)
        return validate(loaded, value, pointer, loaded)
      end

      if schema["type"]
        types = Array(schema["type"])
        unless types.any? { |t| type_ok?(t, value) }
          errors << [pointer, "type"]
          return errors
        end
      end

      if schema.key?("enum") && !schema["enum"].include?(value)
        errors << [pointer, "enum"]
      end

      if value.is_a?(Hash)
        errors.concat(validate_object(schema, value, pointer, root))
      end

      if value.is_a?(Array) && schema["items"].is_a?(Hash)
        value.each_with_index do |item, idx|
          errors.concat(validate(schema["items"], item, "#{pointer}/#{idx}", root))
        end
      end

      if value.is_a?(String)
        errors << [pointer, "minLength"] if schema["minLength"] && value.length < schema["minLength"]
        errors << [pointer, "pattern"] if schema["pattern"] && !Regexp.new(schema["pattern"]).match?(value)
        errors << [pointer, "format"] if schema["format"] == "date-time" && !DATE_TIME.match?(value)
      end

      if (value.is_a?(Integer) || value.is_a?(Float)) && schema["minimum"] && value < schema["minimum"]
        errors << [pointer, "minimum"]
      end

      if (value.is_a?(Integer) || value.is_a?(Float)) && schema["maximum"] && value > schema["maximum"]
        errors << [pointer, "maximum"]
      end

      errors
    end

    private

    def resolve_fragment(root, ref)
      node = root
      ref.delete_prefix("#").split("/").reject(&:empty?).each do |token|
        token = token.gsub("~1", "/").gsub("~0", "~")
        node = node.is_a?(Hash) ? node[token] : nil
      end
      node
    end

    def validate_object(schema, value, pointer, root)
      errors = []
      if schema["minProperties"] && value.size < schema["minProperties"]
        errors << [pointer, "minProperties"]
      end
      Array(schema["required"]).each do |prop|
        errors << ["#{pointer}/#{prop}", "required"] unless value.key?(prop)
      end
      props = schema["properties"] || {}
      props.each do |prop, sub|
        next unless value.key?(prop)

        errors.concat(validate(sub, value[prop], "#{pointer}/#{prop}", root))
      end
      extra = schema["additionalProperties"]
      if extra == false || extra.is_a?(Hash)
        value.each do |key, sub_value|
          next if props.key?(key)

          if extra == false
            errors << ["#{pointer}/#{key}", "additionalProperties"]
          else
            errors.concat(validate(extra, sub_value, "#{pointer}/#{key}", root))
          end
        end
      end
      errors
    end

    def load_ref(ref)
      @cache[ref] ||= JSON.parse(File.read(File.join(@schema_dir, ref)))
    end

    def type_ok?(type, value)
      case type
      when "object" then value.is_a?(Hash)
      when "array" then value.is_a?(Array)
      when "string" then value.is_a?(String)
      when "integer" then value.is_a?(Integer)
      when "number" then value.is_a?(Integer) || value.is_a?(Float)
      when "boolean" then value == true || value == false
      when "null" then value.nil?
      else true
      end
    end
  end

  # Namespace ownership lint rules shared with the runtime profile validators.
  def self.profile_lint(profile)
    errors = []
    return errors unless profile.is_a?(Hash)

    name = profile["profile"]
    source = profile["source"]
    prefixes = (Array(profile["code_prefixes"]) + ["#{source.to_s.upcase}_"]).uniq
    (profile["codes"] || {}).each_key do |code|
      next if prefixes.any? { |prefix| code.start_with?(prefix) }

      errors << ["/codes/#{code}", "namespace"]
    end
    (profile["extensions"] || {}).each_key do |key|
      ok = name.is_a?(String) && key.match?(/\A#{Regexp.escape(name)}\.[a-z][a-z0-9_]*\z/)
      errors << ["/extensions/#{key}", "namespace"] unless ok
    end
    Array(profile["channels"]).each_with_index do |channel, idx|
      next unless channel.is_a?(Hash)

      cname = channel["name"]
      if cname.is_a?(String)
        first = cname.split(".").first
        errors << ["/channels/#{idx}/name", "namespace"] unless [source, name].include?(first)
      end
      if channel.key?("source") && channel["source"] != source
        errors << ["/channels/#{idx}/source", "const"]
      end
    end
    errors
  end

  def self.fail!(failures, message)
    failures << message
  end

  def self.run
    root = ROOT
    failures = []
    validator = SubsetValidator.new(File.join(root, "schema"))

    manifest = JSON.parse(File.read(File.join(root, "manifest.json")))
    version = manifest["schema_version"].to_s
    fail!(failures, "manifest schema_version is not SemVer: #{version.inspect}") unless SEMVER.match?(version)
    major_minor = version.split(".")[0, 2].join(".")
    expected_id_prefix = "https://precono.org/schema/#{major_minor}/"

    # --- Schema files -----------------------------------------------------
    schemas = {}
    (manifest["schemas"] || {}).each do |name, rel_path|
      path = File.join(root, rel_path)
      unless File.file?(path)
        fail!(failures, "schema #{name}: missing file #{rel_path}")
        next
      end
      schema = JSON.parse(File.read(path))
      schemas[name] = schema
      fail!(failures, "schema #{name}: missing $schema draft") unless schema["$schema"]
      expected_id = expected_id_prefix + File.basename(rel_path)
      fail!(failures, "schema #{name}: $id #{schema['$id'].inspect} != #{expected_id}") unless schema["$id"] == expected_id
    end

    # --- Location 0.2 facets ----------------------------------------------
    location_props = (schemas.dig("location", "properties") || {}).keys
    legacy_location = %w[document element_id line column span] & location_props
    unless legacy_location.empty?
      fail!(failures, "location schema still declares 0.1 fields: #{legacy_location.join(', ')}")
    end
    missing_facets = %w[artifact range pointer pointer_scheme symbol context] - location_props
    unless missing_facets.empty?
      fail!(failures, "location schema is missing 0.2 facets: #{missing_facets.join(', ')}")
    end
    if schemas.dig("location", "minProperties") != 1
      fail!(failures, "location schema must declare minProperties: 1")
    end

    # --- Vocabulary: JSON-LD context and ontology -------------------------
    vocab = manifest["vocabulary"] || {}
    expected_namespace = "https://precono.org/ns/#{major_minor}#"
    unless vocab["namespace"] == expected_namespace
      fail!(failures, "manifest vocabulary.namespace #{vocab['namespace'].inspect} != #{expected_namespace}")
    end

    context_path = File.join(root, vocab["context"].to_s)
    if File.file?(context_path)
      context_doc = JSON.parse(File.read(context_path))
      context = context_doc["@context"]
      if !context.is_a?(Hash)
        fail!(failures, "vocabulary context: missing @context object")
      else
        unless context["@vocab"] == expected_namespace
          fail!(failures, "vocabulary context: @vocab #{context['@vocab'].inspect} != #{expected_namespace}")
        end
        unless context["precono"] == expected_namespace
          fail!(failures, "vocabulary context: precono prefix #{context['precono'].inspect} != #{expected_namespace}")
        end
        %w[severity level status classification applicability].each do |term|
          entry = context[term]
          next if entry.is_a?(Hash) && entry["@type"] == "@vocab"

          fail!(failures, "vocabulary context: #{term} must be coerced with @type: @vocab (enum values as IRIs)")
        end
      end
    else
      fail!(failures, "vocabulary context: missing file #{vocab['context'].inspect}")
    end

    ontology_jsonld_path = File.join(root, vocab["ontology"].to_s)
    if File.file?(ontology_jsonld_path)
      ontology_doc = JSON.parse(File.read(ontology_jsonld_path))
      graph = ontology_doc["@graph"]
      if !graph.is_a?(Array) || graph.empty?
        fail!(failures, "vocabulary ontology: missing @graph")
      else
        ids = graph.filter_map { |node| node["@id"] if node.is_a?(Hash) }
        %w[Diagnostic Location Channel LogEvent Diagnostics StreamEnvelope].each do |klass|
          candidates = ["precono:#{klass}", "#{expected_namespace}#{klass}"]
          unless ids.any? { |id| candidates.include?(id) }
            fail!(failures, "vocabulary ontology: missing class precono:#{klass}")
          end
        end
        unless ids.any? { |id| id == expected_namespace.sub(/#\z/, "") }
          fail!(failures, "vocabulary ontology: missing ontology header #{expected_namespace.sub(/#\z/, '')}")
        end
      end
    else
      fail!(failures, "vocabulary ontology: missing file #{vocab['ontology'].inspect}")
    end

    ontology_ttl_path = File.join(root, vocab["ontology_turtle"].to_s)
    if File.file?(ontology_ttl_path)
      ttl = File.read(ontology_ttl_path)
      fail!(failures, "vocabulary ontology turtle: missing owl:Ontology header") unless ttl.include?("owl:Ontology")
      fail!(failures, "vocabulary ontology turtle: missing namespace #{expected_namespace}") unless ttl.include?(expected_namespace)
    else
      fail!(failures, "vocabulary ontology turtle: missing file #{vocab['ontology_turtle'].inspect}")
    end

    # --- Enums ------------------------------------------------------------
    enums_path = File.join(root, manifest.dig("vocabulary", "enums").to_s)
    enums_doc = JSON.parse(File.read(enums_path))
    fail!(failures, "enums.json: $id #{enums_doc['$id'].inspect} != #{expected_id_prefix}enums.json") unless enums_doc["$id"] == "#{expected_id_prefix}enums.json"
    enums = enums_doc["enums"]
    %w[severity level status classification applicability].each do |enum_name|
      values = enums.dig(enum_name, "values")
      unless values.is_a?(Array) && !values.empty? && values.all? { |v| v.is_a?(String) }
        fail!(failures, "enums: #{enum_name}.values must be a non-empty array of strings")
        next
      end
      fail!(failures, "enums: #{enum_name}.values has duplicates") unless values.uniq.length == values.length
    end

    severity_values = enums.dig("severity", "values")
    level_values = enums.dig("level", "values")
    status_values = enums.dig("status", "values")
    classification_values = enums.dig("classification", "values")
    applicability_values = enums.dig("applicability", "values")

    enum_checks = [
      ["diagnostic", schemas.dig("diagnostic", "properties", "severity", "enum"), severity_values],
      ["diagnostic", schemas.dig("diagnostic", "properties", "status", "enum"), status_values],
      ["channel", schemas.dig("channel", "properties", "level", "enum"), level_values],
      ["log_event", schemas.dig("log_event", "properties", "level", "enum"), level_values],
      ["profile", schemas.dig("profile", "properties", "codes", "additionalProperties", "properties",
                              "default_severity", "enum"), severity_values],
      ["profile", schemas.dig("profile", "properties", "channels", "items", "properties", "level", "enum"), level_values],
      ["dictionary", schemas.dig("dictionary", "properties", "codes", "additionalProperties", "properties",
                                 "default_severity", "enum"), severity_values],
      ["diagnostic", schemas.dig("diagnostic", "properties", "classification", "enum"), classification_values],
      ["channel", schemas.dig("channel", "properties", "classification", "enum"), classification_values],
      ["log_event", schemas.dig("log_event", "properties", "classification", "enum"), classification_values],
      ["profile", schemas.dig("profile", "properties", "extensions", "additionalProperties", "properties",
                              "classification", "enum"), classification_values],
      ["profile", schemas.dig("profile", "properties", "channels", "items", "properties", "classification", "enum"),
       classification_values],
      ["diagnostic", schemas.dig("diagnostic", "properties", "fix", "properties", "applicability", "enum"),
       applicability_values],
      ["policy", schemas.dig("policy", "properties", "escalations", "items", "properties", "severity", "enum"),
       severity_values],
    ]
    enum_checks.each do |schema_name, actual, expected|
      next if actual == expected

      fail!(failures, "enum drift in #{schema_name}: #{actual.inspect} != enums.json #{expected.inspect}")
    end

    # --- Profiles ---------------------------------------------------------
    profile_files = Array(manifest["profiles"])
    profile_dir = File.join(root, "profiles")
    on_disk = Dir.children(profile_dir).select { |f| f.end_with?(".json") }.map { |f| "profiles/#{f}" }.sort
    fail!(failures, "manifest profiles #{profile_files.sort.inspect} != files on disk #{on_disk.inspect}") unless profile_files.sort == on_disk

    profiles = {}
    profile_files.each do |rel_path|
      profile = JSON.parse(File.read(File.join(root, rel_path)))
      profiles[rel_path] = profile
      label = rel_path
      schema_errors = validator.validate(schemas["profile"], profile)
      lint_errors = profile_lint(profile)
      (schema_errors + lint_errors).each do |pointer, keyword|
        fail!(failures, "#{label}: #{pointer.empty? ? '/' : pointer} [#{keyword}]")
      end
      base = File.basename(rel_path, ".json")
      fail!(failures, "#{label}: profile name #{profile['profile'].inspect} != file base #{base.inspect}") unless profile["profile"] == base
      fail!(failures, "#{label}: schema_version #{profile['schema_version'].inspect} != manifest #{version.inspect}") unless profile["schema_version"] == version
    end

    # --- Dictionary -------------------------------------------------------
    dictionary_path = File.join(root, manifest.dig("vocabulary", "dictionary").to_s)
    dictionary = JSON.parse(File.read(dictionary_path))
    validator.validate(schemas["dictionary"], dictionary).each do |pointer, keyword|
      fail!(failures, "dictionary.json: #{pointer.empty? ? '/' : pointer} [#{keyword}]")
    end
    fail!(failures, "dictionary schema_version != manifest #{version.inspect}") unless dictionary["schema_version"] == version
    unless dictionary["$id"] == "#{expected_id_prefix}dictionary.json"
      fail!(failures, "dictionary.json: $id #{dictionary['$id'].inspect} != #{expected_id_prefix}dictionary.json")
    end

    # --- Code lifecycle: aliases and replacement must not collide ---------
    code_keys = (dictionary["codes"] || {}).keys
    seen_aliases = {}
    (dictionary["codes"] || {}).each do |code, entry|
      next unless entry.is_a?(Hash)

      replacement = entry["replacement"]
      if replacement.is_a?(String) && !code_keys.include?(replacement)
        fail!(failures, "dictionary.json: code #{code} replacement #{replacement} is not a declared code")
      end
      Array(entry["aliases"]).each do |ali|
        next unless ali.is_a?(String)

        if code_keys.include?(ali) && ali != code
          fail!(failures, "dictionary.json: alias #{ali} of #{code} collides with a declared code")
        end
        if seen_aliases.key?(ali) && seen_aliases[ali] != code
          fail!(failures, "dictionary.json: alias #{ali} is claimed by #{seen_aliases[ali]} and #{code}")
        else
          seen_aliases[ali] = code
        end
      end
    end

    profiles_by_source = profiles.values.group_by { |p| p["source"] }
    (dictionary["codes"] || {}).each do |code, entry|
      source = entry["source"]
      prefixes = Array(profiles_by_source[source]).flat_map do |profile|
        Array(profile["code_prefixes"]) + ["#{source.to_s.upcase}_"]
      end
      prefixes = ["#{source.to_s.upcase}_"] if prefixes.empty?
      prefixes = prefixes.uniq
      next if prefixes.any? { |prefix| code.start_with?(prefix) }

      fail!(failures, "dictionary.json: code #{code} is not in the namespace of source #{source.inspect} (#{prefixes.join(', ')})")
    end

    # --- Profiles must be views of the dictionary -------------------------
    profiles.each do |rel_path, profile|
      (profile["codes"] || {}).each do |code, entry|
        unless dictionary.dig("codes", code) == entry
          fail!(failures, "#{rel_path}: code #{code} does not match the shared dictionary entry")
        end
      end
    end

    code_count = (dictionary["codes"] || {}).size
    channel_count = profiles.values.sum { |p| Array(p["channels"]).size }
    if failures.empty?
      puts "precono schema #{version}: OK"
      puts "  schema files: #{schemas.size}"
      puts "  vocabulary: #{expected_namespace} (#{vocab['context']}, #{vocab['ontology']}, #{vocab['ontology_turtle']})"
      puts "  enums: #{enums.keys.join(', ')}"
      puts "  dictionary codes: #{code_count}"
      puts "  profiles: #{profiles.size} (#{profiles.values.map { |p| p['profile'] }.join(', ')}), channels: #{channel_count}"
      exit 0
    else
      warn "precono schema #{version}: #{failures.size} problem(s)"
      failures.each { |failure| warn "  - #{failure}" }
      exit 1
    end
  end
end

SchemaCheck.run if $PROGRAM_NAME == __FILE__
