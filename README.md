# Precono schema

The single source of truth for **Precono** — the shared core data model for
harmonized diagnostics and logging channels in multi-library toolchains.

Schema version: **0.2.0** (SemVer, draft 2020-12 JSON Schema).

## Contents

| Path | Purpose |
|---|---|
| `manifest.json` | Schema version and the index of schema files, vocabulary, profiles. |
| `schema/diagnostic.schema.json` | `Diagnostic` — errors/warnings emitted as API data. |
| `schema/location.schema.json` | `Location` — abstract, platform-neutral locator: artifact URI reference, range, pointer/pointer_scheme, symbol, context. |
| `schema/channel.schema.json` | `Channel` — a declared dot-namespaced logging channel. |
| `schema/log_event.schema.json` | `LogEvent` — telemetry event on a channel. |
| `schema/diagnostics.schema.json` | `Diagnostics` — a collection payload. |
| `schema/enums.json` | Shared vocabularies: `severity`, `level`, `status`. |
| `schema/dictionary.json` | Shared diagnostic-code dictionary, namespaced per library. |
| `schema/profile.schema.json` | Metaschema for per-library profile fragments. |
| `schema/dictionary.schema.json` | Metaschema for the shared dictionary. |
| `vocabulary/context.jsonld` | JSON-LD context: `@vocab` = `https://precono.org/ns/0.2#`, enum values expanded as IRIs. |
| `vocabulary/ontology.jsonld` | JSON-LD ontology: classes, properties and enum IRIs. |
| `vocabulary/ontology.ttl` | The same ontology in Turtle. |
| `profiles/*.json` | Profile fragments (`example`, `acme`, `globex`, `relaton`, `plurimath`, `kaleidl`, `glossarist`, `lutaml`, `moxml`, `pubid`). |
| `profiles/README.md` | Profile, extension and context-fragment mechanism. |
| `scripts/validate_schema.rb` | Self-contained validator (Ruby stdlib only). |

## Validate

```sh
ruby scripts/validate_schema.rb
```

The script parses the manifest, checks every schema file is draft 2020-12 with
the expected `$id` (`https://precono.org/schema/0.2/<file>`), checks the
vocabulary (`vocabulary/context.jsonld` `@vocab` and enum IRI coercion, the
JSON-LD ontology classes, the Turtle file), checks that every
severity/level/status enum in the schemas matches `schema/enums.json`, checks
the Location schema carries the 0.2 facets and none of the 0.1 fields,
validates `schema/dictionary.json` against its metaschema and namespace
ownership, validates every profile fragment against `profile.schema.json` plus
the namespace lint rules, and confirms each profile's codes match the shared
dictionary entry-for-entry.

## Location 0.2

A `Location` is an abstract, platform-neutral locator. Any subset of the
generic facets may be present, at least one (`minProperties: 1`):

| Facet | Type | Meaning |
|---|---|---|
| `artifact` | string, RFC 3986 URI reference | The unit being analyzed (`file:///C:/...`, `file:///home/...`, `https://...`, `urn:...`, or a relative reference). Replaces `document`: it is a URI, never a bare OS path. |
| `range` | `{start, end}` of positions | Half-open range. A position has `offset` (0-based Unicode scalar-value offset), `line` and `column` (1-based, in Unicode scalar values; newline is LF, CRLF/CR normalised) — at least one coordinate. |
| `pointer` | string | Structural pointer or selector within the artifact. |
| `pointer_scheme` | string | Names the pointer scheme. Recommended: `json-pointer`, `jsonpath`, `xpath`, `css-selector`, `element-id`, `symbol`, `uri-fragment`; profiles may add schemes. |
| `symbol` | string | Symbolic name: function, rule, type, concept. |
| `context` | string | Optional text snippet around the location. |

Profile-declared extension attributes are namespaced as
`<profile>.<attribute>` (e.g. `metanorma.element_id` — the dot form, the same
key syntax as profile `extensions` and diagnostic `metadata`) and unknown fields
are preserved (`additionalProperties: true`); runtimes carry them through
`unmapped`.

### Migration from 0.1

| 0.1 Location field | 0.2 equivalent |
|---|---|
| `document` | `artifact` as an RFC 3986 URI reference (e.g. `file:///home/user/sources/a.adoc`, `file:///C:/work/sources/a.adoc`, or the relative reference `sources/a.adoc`). |
| `element_id` | `pointer` with `pointer_scheme: "element-id"`, e.g. `{"pointer": "clause-5", "pointer_scheme": "element-id"}`; a profile may instead declare a namespaced extension such as `metanorma.element_id`. |
| `line`, `column` | `range: {"start": {"line": 42, "column": 3}, "end": {"line": 42, "column": 3}}` (use the same position for a point). |
| `span` | `range: {"start": {"offset": 1200}, "end": {"offset": 1240}}` (half-open, Unicode scalar values). |

## JSON-LD vocabulary

The vocabulary uses `@vocab` = `https://precono.org/ns/0.2#`.

- **Context**: `vocabulary/context.jsonld` defines the `precono` prefix and
  coerces `severity`, `level` and `status` with `@type: @vocab`, so enum values
  expand to IRIs (`"severity": "error"` → `https://precono.org/ns/0.2#error`).
- **Ontology**: `vocabulary/ontology.jsonld` (and `.ttl`) declares the classes
  `Diagnostic`, `Location`, `Channel`, `LogEvent`, `Diagnostics` (plus `Range`,
  `Position`, `RelatedDiagnostic` and the enum classes `Severity`, `Level`,
  `Status`), their properties, and the enum individuals.
- **Keywords**: messages may carry top-level `@context`, `@type` (e.g.
  `"@type": "precono:Diagnostic"`) and `@id`. The schemas declare the keywords
  with the right JSON types, and runtimes accept them as first-class fields, not
  as unknown (`unmapped`) fields.
- **Profiles**: a profile fragment may carry a `context` map — a JSON-LD local
  context fragment for its namespaced extension attributes (see
  `profiles/example.json`). Message contexts merge the core context with the
  contributing profile fragments.

## Cross-platform and runtime independence

Normative rules (see also `precono/docs` PS 0001):

- Plain JSON Schema draft 2020-12 only. Every runtime validates from the same
  schema files against the same shared conformance vectors, in a CI matrix over
  Linux, macOS and Windows.
- Text is Unicode; offsets, lines and columns are counted in **Unicode scalar
  values** — not UTF-16 code units and not UTF-8 bytes. Newline is LF (CRLF and
  CR normalised to LF).
- `artifact` is an RFC 3986 URI reference; `timestamp` is an RFC 3339 timestamp
  with an offset; declared integers are JSON integers.
- Canonical JSON for hashing and signing is **RFC 8785 (JCS)**: deterministic
  serialisation, sorted keys (UTF-16 code-unit order), ECMAScript number
  formatting. Runtimes expose a `canonical_json` / `canonicalize` entry point.
- Namespaced extension attributes; unknown fields preserved in `unmapped` and
  written back at the top level.

## Consuming the schema

- Runtimes (`precono-rs`, `precono-ruby`, `precono-python`, `precono-ts`)
  include this repository as a `precono-schema/` submodule and load
  `precono-schema/schema/*.json` for validation and enum values.
- Conformance vectors live in
  [`precono/precono-testsuite`](https://github.com/precono/precono-testsuite).
- Prose specifications live in
  [`precono/docs`](https://github.com/precono/docs) and at
  [www.precono.org](https://www.precono.org).

## Versioning

`schema_version` is SemVer. Additive changes (new optional attributes, new
codes, new profiles, new enum values) bump the minor version; a breaking change
bumps the major version. 0.2.0 is a breaking change for `Location` (the
document-shaped `{document, element_id, line, column, span}` became the abstract
locator above). Unknown fields from newer emitters are preserved in `unmapped`
so older consumers never break on additive changes.

## License

MIT — see [LICENSE](LICENSE).
