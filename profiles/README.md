# Precono profiles

A **profile** is a library's contribution to the Precono registry. It is a JSON
document validated against [`schema/profile.schema.json`](../schema/profile.schema.json).
A profile declares:

| Field | Meaning |
|---|---|
| `profile` | Profile name. Same lowercase namespace as `source`. |
| `source` | The value the library puts in `Diagnostic.source` / `Channel.source`. |
| `schema_version` | The Precono schema version the profile targets (SemVer). |
| `profile_version` | SemVer of the profile itself (optional, default `0.2.0`). |
| `code_prefixes` | Diagnostic-code prefixes the library owns (e.g. `ACME_`). Extends the implicit `SOURCE` uppercased plus `_` prefix. |
| `codes` | Diagnostic-code dictionary entries owned by the library (same entry shape as `schema/dictionary.json`). |
| `extensions` | Namespaced extension attributes the library may place in `metadata`. |
| `channels` | Channels (dot-namespaced names) the library declares and emits on. |
| `context` | Optional JSON-LD context fragment for the profile's namespaced extension attributes. |

## JSON-LD context fragments

A profile may contribute a JSON-LD context fragment so its extension attributes
have IRIs. The fragment is a JSON-LD local context map, merged into a message's
`@context` alongside `https://precono.org/ns/0.2/context.jsonld`:

```json
"context": {
  "example.run_id": "https://precono.org/ns/example#run_id",
  "example.step": "https://precono.org/ns/example#step"
}
```

The core context (`vocabulary/context.jsonld`) sets `@vocab` to
`https://precono.org/ns/0.2#` and coerces `severity`, `level` and `status` with
`@type: @vocab` so enum values expand to IRIs. A message can then say:

```json
{
  "@context": [
    "https://precono.org/ns/0.2/context.jsonld",
    { "example.run_id": "https://precono.org/ns/example#run_id" }
  ],
  "@type": "precono:Diagnostic",
  "code": "EXAMPLE_NOTICE",
  "severity": "info",
  "message": "Workflow step completed.",
  "source": "example",
  "metadata": { "example.run_id": "run-42" }
}
```

## Extension mechanism

Extension attributes are carried in the `metadata` map of a `Diagnostic` (and in
`attributes` of a `LogEvent`), and — for location-scoped attributes — in the
unknown fields of a `Location` (e.g. `location["metanorma.element_id"]`), keyed
as `<profile>.<attribute>`:

```json
{
  "metadata": {
    "acme.record_id": "ISO 12345",
    "globex.document_type": "article"
  }
}
```

Each profile declares the extension attributes it owns in `extensions`:

```json
"extensions": {
  "acme.record_id": {
    "type": "string",
    "description": "Identifier of the bibliographic item being processed.",
    "applies_to": ["Diagnostic", "LogEvent"]
  }
}
```

Rules (enforced when a host validates a message against a profile registry):

- The key syntax is the dot form `<profile>.<attribute>` everywhere (metadata,
  attributes and `Location` extension fields); the colon form `profile:attribute`
  is not an extension key.
- An extension key starts with the owning profile name followed by `.`.
- A namespaced key (`<prefix>.<attribute>`) must be declared by some registered profile.
  Undeclared namespaced keys are rejected (`undeclared_extension`).
- The declared `type` (`string`, `integer`, `number`, `boolean`, `object`, `array`)
  must match the JSON value (`type`).
- Plain (unnamespaced) keys in `metadata` are free-form and never rejected.
- A `Location`'s namespaced unknown fields are checked the same way: a key
  matching `<prefix>.<attribute>` must be declared in the owning profile's
  `extensions` (with `"Location"` in `applies_to`) or it is rejected with
  `undeclared_extension` at `/location/<key>`, and its `type` must match.

## Namespace ownership rules

A profile fragment is validated against the metaschema, then linted for namespace
ownership:

| Rule | Violation keyword | Pointer |
|---|---|---|
| Every code starts with `source` uppercased plus `_`, or one of `code_prefixes` | `namespace` | `/codes/<CODE>` |
| Every extension key is `<profile>.<attribute>` | `namespace` | `/extensions/<key>` |
| Every channel's first name segment equals `source` (or `profile`) | `namespace` | `/channels/<index>/name` |
| Every channel's `source` equals the profile `source` | `const` | `/channels/<index>/source` |

The full conformance cases live in
[`precono-testsuite`](https://github.com/precono/precono-testsuite)
(`vectors/profiles.json`).

## Shipping a profile

1. Copy `profiles/example.json` to `profiles/<library>.json` in this repository
   and remove the illustrative entries.
2. Fill in the library's `source`, codes (add the same entries to
   `schema/dictionary.json`), extensions, and channels.
3. Add the path to `profiles` in `manifest.json`.
4. Run `ruby scripts/validate_schema.rb` — it validates the metaschema, the
   namespace lint rules, and that every profile code matches its dictionary entry.

Libraries consume the profile at runtime through their Precono provider API —
for example a Ruby library can expose `Precono.profile(MyLib::PROFILE)` — and the
host aggregates all declared profiles into one `Precono::Registry`. A library
never depends on the host; the host queries providers.
