# Precono schema

The single source of truth for **Precono** — the shared core data model for
harmonized diagnostics and logging channels in multi-library toolchains.

Schema version: **0.3.0** (SemVer, draft 2020-12 JSON Schema).

## Contents

| Path | Purpose |
|---|---|
| `manifest.json` | Schema version and the index of schema files, vocabulary, profiles. |
| `schema/diagnostic.schema.json` | `Diagnostic` — errors/warnings emitted as API data. |
| `schema/location.schema.json` | `Location` — abstract, platform-neutral locator: artifact URI reference, range, pointer/pointer_scheme, symbol, context. |
| `schema/channel.schema.json` | `Channel` — a declared dot-namespaced logging channel. |
| `schema/log_event.schema.json` | `LogEvent` — telemetry event on a channel. |
| `schema/diagnostics.schema.json` | `Diagnostics` — a collection payload (with optional `provenance`). |
| `schema/provenance.schema.json` | `Provenance` — producing tool, schema version and input digest of a diagnostic set. |
| `schema/stream_envelope.schema.json` | `StreamEnvelope` — one record of a Precono JSONL stream: seq, timestamp, correlation_id, process and message. |
| `schema/policy.schema.json` | `Policy` — portable filter, routing, escalation, suppression, sampling and budget document. |
| `schema/enums.json` | Shared vocabularies: `severity`, `level`, `status`, `classification`, `applicability`. |
| `schema/dictionary.json` | Shared diagnostic-code dictionary, namespaced per library. |
| `schema/profile.schema.json` | Metaschema for per-library profile fragments. |
| `schema/dictionary.schema.json` | Metaschema for the shared dictionary. |
| `vocabulary/context.jsonld` | JSON-LD context: `@vocab` = `https://precono.org/ns/0.3#`, enum values expanded as IRIs. |
| `vocabulary/ontology.jsonld` | JSON-LD ontology: classes, properties and enum IRIs. |
| `vocabulary/ontology.ttl` | The same ontology in Turtle. |
| `profiles/*.json` | Profile fragments (`example`, `acme`, `globex`, `relaton`, `metanorma`, `plurimath`, `kaleidl`, `glossarist`, `lutaml`, `moxml`, `pubid`). |
| `profiles/README.md` | Profile, extension and context-fragment mechanism. |
| `scripts/validate_schema.rb` | Self-contained validator (Ruby stdlib only). |

## Validate

```sh
ruby scripts/validate_schema.rb
```

The script parses the manifest, checks every schema file is draft 2020-12 with
the expected `$id` (`https://precono.org/schema/0.3/<file>`), checks the
vocabulary (`vocabulary/context.jsonld` `@vocab` and enum IRI coercion, the
JSON-LD ontology classes, the Turtle file), checks that every
severity/level/status/classification/applicability enum in the schemas matches `schema/enums.json`, checks
the Location schema carries the 0.2 facets and none of the 0.1 fields,
checks the code lifecycle metadata (aliases, replacement) of the dictionary,
validates `schema/dictionary.json` against its metaschema and namespace
ownership, validates every profile fragment against `profile.schema.json` plus
the namespace lint rules, and confirms each profile's codes match the shared
dictionary entry-for-entry.

## Schema compatibility checking

`scripts/check_compat.rb` enforces the PS 0001 additive change policy between two
schema trees: `ruby scripts/check_compat.rb OLD_DIR NEW_DIR`, or
`ruby scripts/check_compat.rb --base origin/main` to compare the working tree
against a git ref (CI runs it on every pull request). A minor bump rejects
breaking changes (removed properties or codes, narrowed types or enums, new
required properties, raised bounds); a major bump reports them as allowed.
`ruby scripts/check_compat_test.rb` covers the rules.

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

The vocabulary uses `@vocab` = `https://precono.org/ns/0.3#`.

- **Context**: `vocabulary/context.jsonld` defines the `precono` prefix and
  coerces `severity`, `level`, `status`, `classification` and `applicability`
  with `@type: @vocab`, so enum values expand to IRIs (`"severity": "error"` → `https://precono.org/ns/0.3#error`).
- **Ontology**: `vocabulary/ontology.jsonld` (and `.ttl`) declares the classes
  `Diagnostic`, `Location`, `Channel`, `LogEvent`, `Diagnostics`,
  `StreamEnvelope` (plus `Range`, `Position`, `RelatedDiagnostic`, `Fix`,
  `FixEdit`, `Provenance`, `Policy` and the enum classes `Severity`, `Level`,
  `Status`, `Classification`, `Applicability`), their properties, and the enum
  individuals.
- **Keywords**: messages may carry top-level `@context`, `@type` (e.g.
  `"@type": "precono:Diagnostic"`) and `@id`. The schemas declare the keywords
  with the right JSON types, and runtimes accept them as first-class fields, not
  as unknown (`unmapped`) fields.
- **Profiles**: a profile fragment may carry a `context` map — a JSON-LD local
  context fragment for its namespaced extension attributes (see
  `profiles/example.json`). Message contexts merge the core context with the
  contributing profile fragments.


## Schema 0.3.0 additions

0.3.0 is an additive minor release adopting the PS 0002 agenda (see
`precono/docs`):

- **Actionable diagnostics (`fix`)** on `Diagnostic`: `applicability`
  (`safe` | `unsafe` | `manual`), `confidence` (0..1, validated with the new
  `maximum` keyword), `rationale`, `edits` (each `{location, replacement?}` where
  `location` is a `Location`) and `links` (URI references).
- **Classification labels**: optional `classification` (`public` | `internal` |
  `private` | `secret`) on `Diagnostic`, `Channel`, `LogEvent`, profile
  extension declarations and profile channel declarations. The most restrictive
  label in scope wins (`public < internal < private < secret`).
- **Code lifecycle**: dictionary and profile code entries gain optional
  `deprecated` (boolean), `replacement` (code) and `aliases` (former codes
  accepted as aliases). `validate_schema.rb` rejects alias collisions and
  unknown replacements.
- **Signed profiles**: optional top-level `signature` on a profile
  (`algorithm` `ed25519`, `keyid`, `value` base64). `profile_digest(profile)` is
  the lowercase hex SHA-256 of the RFC 8785 canonical JSON of the profile with
  the `signature` member removed.
- **Provenance** on `Diagnostics` (`provenance.schema.json`): `tool`
  (`name`, optional `version`), `schema_version`, `input_digest`
  (`algorithm: sha256`, 64-hex `value`), optional `correlation_id` and
  `produced_at`.
- **Stream envelope** (`stream_envelope.schema.json`): `schema_version`,
  `message`, optional `seq`, `timestamp`, `correlation_id`, `process`
  (`pid`, `runtime`, `command`). Validating an envelope validates `message`
  against its detected message target at `/message/<pointer>`.
- **Policy** (`policy.schema.json`): `filter`, `routing`, `escalations`,
  `suppressions` (with `owner` and `expires`), `sampling` (`rate`) and `budget`
  (`max`). Selector/filter/routing grammar and evaluation semantics are
  specified in the testsuite runtime contract and PS 0001.
- **Registry strict validation**: `unknown_code` and `deprecated_code` at
  `/code` (see `profiles/README.md`), plus alias resolution.
- **Validator keyword**: `maximum` (violation keyword `maximum`).

## Federation conventions

### Schema-version negotiation

`negotiate_schema(offered, supported)` (a runtime helper pinned by
`vectors/federation.json` in precono-testsuite) negotiates the schema version
between a producer's offered versions and a consumer's supported versions:

- each version is a strict `MAJOR.MINOR.PATCH` string; entries that do not
  match that shape are ignored;
- compatibility is by `MAJOR.MINOR` (additive minor releases are tolerated
  through `unmapped`; consumers pin a major.minor and reject unknown majors);
- the result is the numerically highest common `MAJOR.MINOR` formatted
  `"<major>.<minor>"` (`0.10` > `0.9`), or `null` when no major.minor overlaps.

### Signed-profile trust pins and revocation

The `profile_digest` (see `profiles/README.md`) is the trust anchor for a
signed profile. A host pins trusted keys as a map `keyid -> profile_digest`
and maintains a revoked-key list. `profile_trust(profile, trusted_keys,
revoked_keyids)` returns, in precedence order:

1. `unsigned` — the profile has no `signature` object;
2. `revoked` — the signature `keyid` is listed in `revoked_keyids`;
3. `unknown_key` — the keyid is absent from `trusted_keys`;
4. `digest_mismatch` — `profile_digest(profile)` differs from
   `trusted_keys[keyid]` (case-insensitive hex comparison);
5. `trusted` — the pinned digest matches.

Cryptographic signature verification itself is out of scope of the data model:
the host performs it against its key material, while the pinned digest binds
the exact canonical profile bytes. Published profiles are listed with their
digests in the hosted profile index at
`https://www.precono.org/schema/0.3/profiles/index.json`
(`{"schema_version": "0.3.0", "profiles": {"<profile>": "<profile_digest>"}}`).

See `COMPATIBILITY.md` for the additive change policy and deprecation cycle.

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
locator above). 0.3.0 is additive: new optional attributes, enum values,
schemas and targets, with unknown fields preserved in `unmapped` so older
consumers never break on additive changes.

Runtime package versions follow the engine: `MAJOR.MINOR.PATCH` is
`engine_major.engine_minor.runtime_patch`, where the first two components
match the schema version the runtime implements (currently `0.3`) and the
third is an independent runtime patch. The aligned runtime releases for
engine `0.3` are `0.3.0`.

## License

MIT — see [LICENSE](LICENSE).
