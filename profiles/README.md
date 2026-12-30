# Precono profiles

A **profile** is a library's contribution to the Precono registry. It is a JSON
document validated against [`schema/profile.schema.json`](../schema/profile.schema.json).
A profile declares:

| Field | Meaning |
|---|---|
| `profile` | Profile name. Same lowercase namespace as `source`. |
| `source` | The value the library puts in `Diagnostic.source` / `Channel.source`. |
| `schema_version` | The Precono schema version the profile targets (SemVer). |
| `profile_version` | SemVer of the profile itself (optional, default `0.3.0`). |
| `code_prefixes` | Diagnostic-code prefixes the library owns (e.g. `ACME_`). Extends the implicit `SOURCE` uppercased plus `_` prefix. |
| `codes` | Diagnostic-code dictionary entries owned by the library (same entry shape as `schema/dictionary.json`, including `deprecated`, `replacement` and `aliases`). |
| `extensions` | Namespaced extension attributes the library may place in `metadata`. |
| `channels` | Channels (dot-namespaced names) the library declares and emits on. |
| `context` | Optional JSON-LD context fragment for the profile's namespaced extension attributes. |
| `signature` | Optional detached signature object (`algorithm` `ed25519`, `keyid`, `value` base64) over the canonical profile digest. |

## JSON-LD context fragments

A profile may contribute a JSON-LD context fragment so its extension attributes
have IRIs. The fragment is a JSON-LD local context map, merged into a message's
`@context` alongside `https://precono.org/ns/0.3/context.jsonld`:

```json
"context": {
  "example.run_id": "https://precono.org/ns/example#run_id",
  "example.step": "https://precono.org/ns/example#step"
}
```

The core context (`vocabulary/context.jsonld`) sets `@vocab` to
`https://precono.org/ns/0.3#` and coerces `severity`, `level` and `status` with
`@type: @vocab` so enum values expand to IRIs. A message can then say:

```json
{
  "@context": [
    "https://precono.org/ns/0.3/context.jsonld",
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

## Code lifecycle

A code entry (in a profile's `codes` and in the shared dictionary) may carry:

- `deprecated: true` — the code is being retired; keep emitting and accepting it
  for at least one minor cycle and name the replacement;
- `replacement` — the code to use instead (must be a declared dictionary code);
- `aliases` — former codes accepted as aliases of this code (an alias must not
  collide with a declared code or another entry's alias).

Registry validation (`validate_with_registry`) in its normal mode is unchanged.
In strict mode, for a diagnostic whose source's profile declares a non-empty
`codes` map: a code that is neither a declared code nor an alias of one is
flagged `/code` `unknown_code`; a code that resolves (itself or as an alias) to
an entry with `deprecated: true` is flagged `/code` `deprecated_code`.

## Data classification

Channel declarations and extension declarations in a profile may carry
`classification` (`public` | `internal` | `private` | `secret`). The most
restrictive label in scope wins (`public < internal < private < secret`).

## Signed profiles

A profile may carry a top-level `signature` object:

```json
"signature": { "algorithm": "ed25519", "keyid": "acme-2026", "value": "<base64 signature>" }
```

The signature is detached over the **profile digest**: the lowercase hex
SHA-256 of the RFC 8785 canonical JSON of the profile object with the top-level
`signature` member removed (whether or not a signature is present). Runtimes
expose `profile_digest(profile)`; signature verification is performed by the
host with its trusted key set.

The hosted profile index at
`https://www.precono.org/schema/0.3/profiles/index.json` lists every published
profile with its `profile_digest` for pinning. Hosts pin trusted keys
(`keyid -> profile_digest`) and revoked key ids; the federation helper
`profile_trust(profile, trusted_keys, revoked_keyids)` returns `unsigned`,
`revoked`, `unknown_key`, `digest_mismatch` or `trusted` (see the schema
README section "Federation conventions").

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
