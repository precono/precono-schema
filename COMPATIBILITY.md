# Compatibility policy

Precono versions the contract with `schema_version` (`MAJOR.MINOR.PATCH`).
Schema `0.x` minor releases are additive and backwards compatible: existing
messages remain valid; consumers built for an older minor tolerate messages
from a newer emitter because unknown fields are preserved in `unmapped` and
written back on serialization.

## Runtime versions

Runtime package versions follow the engine version:
`MAJOR.MINOR.PATCH` is read as
`engine_major.engine_minor.runtime_patch`, where `engine_major.engine_minor`
matches the schema version (`schema_version`) the runtime implements and
`runtime_patch` increments independently for runtime releases that do not
change the schema contract. With schema `0.3.0`, the aligned runtime releases
are `0.3.0` (Rust reference crate and binaries, Ruby, Python, TypeScript and
Go). A runtime patch release does not change `schema_version`; an engine
minor release (for example `0.4.0`) starts a new runtime patch line. The
runtime package version is not a `schema_version` value and is never written
into messages.

## Additive (minor) changes

| Change | Bump |
|---|---|
| New optional attribute on an existing object | minor |
| New diagnostic code in the dictionary or a profile | minor |
| New profile fragment | minor |
| New channel declared by a profile | minor |
| New enum value | minor |
| New extension declaration | minor |
| New schema object or validation target | minor |
| New derived computation, projection, policy or stream helper pinned by conformance vectors | minor |
| New runtime-contract helper pinned by conformance vectors (for example federation helpers) | minor |
| New required attribute, renamed or removed attribute, narrowed enum, changed type or meaning | major |

Major releases (breaking changes) require explicit migration: consumers pin
the `schema_version` major.minor they validate against and reject unknown
majors.

## Machine-checked enforcement

```sh
ruby scripts/check_compat.rb --base origin/main   # compare working tree to a base revision
ruby scripts/check_compat.rb OLD_DIR NEW_DIR      # compare two schema directories
ruby scripts/check_compat_test.rb                 # self-tests
```

`check_compat.rb` applies the policy above and exits non-zero on any
non-additive change; CI runs it on every pull request against the base branch.
Every schema change must keep the policy, the validation script
(`ruby scripts/validate_schema.rb`), the conformance vectors and all runtimes
in step.

## Deprecation cycle

1. Mark the dictionary entry (and its profile entry) `"deprecated": true`,
   name the `replacement` code and list former spellings in `aliases`. This is
   an additive minor change.
2. Keep emitting and accepting the deprecated code — and its aliases — for at
   least one minor cycle. Strict registry validation flags it with
   `deprecated_code` but does not reject it.
3. Remove it only in a major version.

## Version negotiation

Producers and consumers negotiate the schema version with
`negotiate_schema(offered, supported)`: the numerically highest common
`MAJOR.MINOR` among strict `MAJOR.MINOR.PATCH` entries, or `null` when no
version overlaps (see the README section "Federation conventions" and
`vectors/federation.json` in precono-testsuite).
