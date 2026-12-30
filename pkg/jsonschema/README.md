# jsonschema

Pure-Blood, zero-`unsafe` JSON Schema compiler and validator (`namespace jsonschema`,
`caps: []`, no FFI, no I/O). Depends only on [`pkg/regex`](../regex/README.md).

## Design

- **Flat node arena & interned pointers:** `Schema.compile` and `Registry.compile`
  compile schemas once into a flat `Vec` of nodes with an interned parent-pointer
  path tree, so long property names are never copied per node. Full RFC 6901
  pointer strings are materialized only when reporting an `Error` or `Violation`.
- **Exact decimal numbers (arbitrary exponents):** `type: "integer"`, `const`,
  `enum`, `uniqueItems`, `minimum`/`maximum`, `exclusiveMinimum`/`exclusiveMaximum`,
  and `multipleOf` normalize `std.json.Number.text` directly, including exponents
  outside `i64` (for example `1e9223372036854775808`). Malformed numeric text fails
  closed.
- **Scaling & safe defaults:** untrusted keys use `std.BTreeMap` and `std.BTreeSet`
  (never unseeded hash maps). `uniqueItems` runs in O(n log n) using injective,
  length-framed canonical keys in a `std.BTreeSet`. Object validation scans
  `Object { keys, values }` in one indexed pass with binary search over sorted
  `properties` and `required`. `pattern` and `patternProperties` use
  non-backtracking `regex.Matcher`.
- **Bounded evaluation:** `Options` caps `max_depth` (128), `max_nodes` (32,768),
  `max_steps` (250,000), `max_violations` (64), and `max_violation_bytes` (1 MiB,
  always retaining at least one violation). Hitting `max_depth` or `max_steps`
  returns `Verdict.LimitExceeded`. Instance pointers reuse one scratch buffer
  (untouched in `Schema.is_valid`).
- **Annotation fast path:** `unevaluatedProperties` and `unevaluatedItems` track
  evaluated keys and indices across in-place applicators, `$ref`, and `$dynamicRef`.
  Subtrees without an enclosing `unevaluated*` keyword skip annotation tracking and
  short-circuit `anyOf` on the first match.
- **References without I/O:** supports local `#` / `#/...` RFC 6901 pointers,
  relative and embedded `$id` resources (resolved via `std.url.resolve`),
  resource-scoped `$anchor`, `$dynamicAnchor` / `$dynamicRef`, and caller-supplied
  external documents via `Registry`. Unregistered external URIs fail closed with
  `Error.Kind.UnsupportedRef`.
- **Dialects:** `Dialect.Draft2020_12` (default, also used by OpenAPI 3.1) and
  `Dialect.OpenApi3_0` (`nullable: true` and boolean `exclusiveMinimum` /
  `exclusiveMaximum`).

## Scope and limitations

- `format` defaults to `FormatMode.Annotation` (per Draft 2020-12).
  `FormatMode.Assert` delegates `uuid` (`std.Uuid.parse`), `date`
  (`std.time.parse_date`), `date-time` (`std.time.parse_rfc3339`), `ipv4` and `ipv6`
  (`std.sys.SocketAddr.parse_ip`), `uri` (`std.url.parse`), `json-pointer`, and
  `regex`; other format names succeed as annotations.
- Custom `$vocabulary` metaschemas that disable standard vocabularies are not
  evaluated; all Draft 2020-12 validation and applicator keywords stay active.
- `pattern` uses `pkg/regex` syntax rather than full ECMA-262 (backreferences are
  refused at compile time with `Error.Kind.InvalidPattern`).
- `multipleOf` with a divisor having more than 19 significant digits and an exponent
  gap above 4,096 returns `false`.
- `contentEncoding`, `contentMediaType`, and `contentSchema` are annotations.

## API

- `Schema` (`compile`, `validate`, `is_valid`)
- `Registry` (`new`, `insert`, `len`, `compile`)
- `Options`, `Dialect`, `FormatMode`
- `Verdict` (`.Valid`, `.Invalid { violations }`, `.LimitExceeded { kind }`),
  `Violation`, `LimitKind`
- `Error`, `Error.Kind`
