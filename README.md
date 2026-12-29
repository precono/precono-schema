# Precono schema

The single source of truth for **Precono** — the shared core data model for
harmonized diagnostics and logging channels in multi-library toolchains.

Schema version: **0.1.0** (SemVer, draft 2020-12 JSON Schema).

## Contents

| Path | Purpose |
|---|---|
| `manifest.json` | Schema version and the index of schema files, vocabulary, profiles. |
| `schema/diagnostic.schema.json` | `Diagnostic` — errors/warnings emitted as API data. |
| `schema/location.schema.json` | `Location` — document / element / line / column / span. |
| `schema/channel.schema.json` | `Channel` — a declared dot-namespaced logging channel. |
| `schema/log_event.schema.json` | `LogEvent` — telemetry event on a channel. |
| `schema/diagnostics.schema.json` | `Diagnostics` — a collection payload. |
| `schema/enums.json` | Shared vocabularies: `severity`, `level`, `status`. |
| `schema/dictionary.json` | Shared diagnostic-code dictionary, namespaced per library. |
| `schema/profile.schema.json` | Metaschema for per-library profile fragments. |
| `schema/dictionary.schema.json` | Metaschema for the shared dictionary. |
| `profiles/*.json` | Profile fragments (`example`, `acme`, `globex`, `relaton`, `plurimath`, `kaleidl`, `glossarist`). |
| `profiles/README.md` | Profile and extension mechanism. |
| `scripts/validate_schema.rb` | Self-contained validator (Ruby stdlib only). |

## Validate

```sh
ruby scripts/validate_schema.rb
```

The script parses the manifest, checks every schema file is draft 2020-12 with
the expected `$id`, checks that every severity/level/status enum in the schemas
matches `schema/enums.json`, validates `schema/dictionary.json` against its
metaschema and namespace ownership, validates every profile fragment against
`profile.schema.json` plus the namespace lint rules, and confirms each profile's
codes match the shared dictionary entry-for-entry.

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
bumps the major version. Unknown fields from newer emitters are preserved in
`unmapped` so older consumers never break on additive changes.

## License

MIT — see [LICENSE](LICENSE).
