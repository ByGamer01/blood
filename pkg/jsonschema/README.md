# jsonschema

Pure-Blood, zero-`unsafe` JSON Schema compiler and validator (`namespace jsonschema`,
`caps: []`, no FFI, no I/O), plus RFC 6901 JSON Pointer helpers. Depends only on
[`pkg/regex`](../regex/README.md).

## Design

- **Flat node arena:** `compile`, `compile_str`, and `compile_with_registry` compile
  schemas once into a flat `Vec` indexed by sealed `SchemaId` values. `Compiled` is
  immutable and reusable across many `validate` / `is_valid` calls.
- **Exact decimal numbers:** `type: "integer"`, `const`, `enum`, `uniqueItems`,
  `minimum`/`maximum`, `exclusiveMinimum`/`exclusiveMaximum`, and `multipleOf`
  operate on normalized decimal digits from `std.json.Number.text` (so `1 == 1.0`,
  `-0 == 0`, `0.0075` is a multiple of `0.0001`, and integers past 2^53 stay exact).
- **Safe defaults & bounds:** untrusted keys use `std.BTreeMap` and `std.BTreeSet`
  (never unseeded hash maps). `pattern` and `patternProperties` run through
  `regex.Matcher` (non-backtracking, unanchored). `Options` bounds `max_depth` (128),
  `max_nodes` (32,768), and `max_steps` (250,000); hitting an evaluation bound returns
  `Verdict.LimitExceeded` rather than silently reporting valid or invalid.
- **Annotation fast path:** `unevaluatedProperties` and `unevaluatedItems` track
  evaluated keys and indices across `properties`, `patternProperties`,
  `additionalProperties`, `prefixItems`, `items`, `contains`, `dependentSchemas`,
  `allOf`, `anyOf`, `oneOf`, `if`/`then`/`else`, `$ref`, and `$dynamicRef`. Subtrees
  without an enclosing `unevaluated*` keyword skip annotation tracking and
  short-circuit `anyOf` on the first match.
- **References without I/O:** supports local `#` / `#/...` RFC 6901 pointers,
  relative and embedded `$id` resources (resolved via `std.url.resolve`),
  resource-scoped `$anchor`, `$dynamicAnchor` / `$dynamicRef`, and caller-supplied
  external documents via `Registry`. Unregistered external URIs fail closed with
  `CompileError.Kind.UnsupportedRef`.
- **Dialects:** `Dialect.Draft2020_12` (default, also used by OpenAPI 3.1) and
  `Dialect.OpenApi3_0` (`nullable: true` and boolean `exclusiveMinimum` /
  `exclusiveMaximum`).

## Scope and limitations

- `format` defaults to `FormatMode.Annotation` (never fails validation, per Draft
  2020-12). `FormatMode.Assert` checks `uuid` (`std.Uuid.parse`), `date`
  (`std.time.parse_date`), `date-time` (`std.time.parse_rfc3339`), `ipv4` and `ipv6`
  (`std.sys.SocketAddr.parse_ip`), `uri` (`std.url.parse`), `json-pointer`, and
  `regex`; other format names succeed as annotations.
- Custom `$vocabulary` metaschemas that disable standard vocabularies are not
  evaluated; all Draft 2020-12 validation and applicator keywords stay active.
- `pattern` uses `pkg/regex` syntax rather than full ECMA-262 (for example,
  backreferences are refused at compile time with `CompileError.Kind.InvalidPattern`).
- `multipleOf` with a divisor having more than 19 significant digits and an exponent
  gap above 4,096 returns `false`.
- `contentEncoding`, `contentMediaType`, and `contentSchema` are treated as
  annotations (per Draft 2020-12).

## API

- **Compile:** `compile`, `compile_str`, `compile_with_registry`, `Registry`
  (`new`, `insert`, `insert_str`, `len`), `Options`, `Dialect`, `FormatMode`,
  `CompileError`, `CompileError.Kind`, `Compiled`, `SchemaId`.
- **Validate:** `validate`, `validate_str`, `is_valid`, `Verdict`, `Violation`,
  `LimitKind`, `json_equal`.
- **JSON Pointer (RFC 6901):** `pointer_child`, `unescape_token`, `parse_pointer`,
  `parse_fragment`, `parse_array_index`, `lookup_pointer`, `format_pointer`,
  `sorted_object_keys`, `PointerError`.
