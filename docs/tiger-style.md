# TigerStyle for Praxis

This contract applies to all tracked Zig code in Praxis, including implementation,
tests, demos, and build tools. It adapts
[TigerBeetle TigerStyle at `ba8d4b3`](https://github.com/tigerbeetle/tigerbeetle/blob/ba8d4b347cbb29057fd52243d2909b7a830f9336/docs/TIGER_STYLE.md)
and the
[skills-zig TigerStyle contract](https://github.com/tkersey/skills-zig/blob/60e112f78c5de71958a288cbe4f723ca73116153/docs/engineering/TIGER_STYLE.md)
to Praxis's bounded finite derivations, zero-dependency Zig toolchain, and
offline-verifiable proofs. Safety, performance, and developer experience are the
priorities, in that order.

## Design, bounds, and ownership

- State valid inputs, rejected states, resource bounds, and failure cleanup
  before choosing a representation.
- Bound every derivation, traversal, worklist, and buffer explicitly. Replace
  runtime call-stack recursion with bounded iterative stacks or loops whose
  depth/work bound is visible and checked.
- Keep all capabilities explicit: thread allocators and `std.Io` through
  boundaries. Do not acquire `std.heap.page_allocator`, `std.heap.smp_allocator`,
  or `std.Io.Threaded.global_single_threaded` in production code.
- Distinguish programmer invariants from operating errors:
  - Return malformed inputs, exhausted work/memory budgets, and I/O failures as
    explicit errors; never discard errors with `catch {}`, `catch |_| {}`, or
    `catch unreachable`.
  - Pair `std.debug.assert` invariants across meaningful boundaries (such as
    wire codec encode↔decode and admission). Because Praxis qualifies in
    `ReleaseSafe`, those assertions remain live.
- Preserve Praxis's architectural import boundaries enforced by `tools/check.zig`
  and keep `build.zig.zon` free of development-only dependencies.

## Source shape, naming, and comments

- Keep functions and test blocks within 70 physical lines and Zig lines within
  100 columns (`\\` multiline string data is exempt).
- Use `camelCase` for functions (matching the Zig standard library), `snake_case`
  for files, variables, and constants, and big-endian units/qualifiers last for
  new limit constants (such as `depth_max`, `work_limit_max`, `output_bytes_max`).
- Avoid redundant comments that restate what code does; use concise *why*
  comments to document non-obvious invariants, bounds, and protocol constraints.
  Put change rationale in commit messages so it stays durable in `git blame`.

## Mechanical gate

`tools/tiger_style.zig` runs the pinned `skills-zig` native auditor
(`60e112f78c5de71958a288cbe4f723ca73116153`) outside `build.zig.zon`. It runs
the auditor's self-tests and executes `audit-commit --head HEAD --forbid-global-capabilities`
over raw Git blobs of every tracked `.zig` file in a clean commit.

```sh
zig build check test test-wasm --summary all
zig build test -Doptimize=ReleaseSafe --summary all
zig test tools/tiger_style.zig
zig run tools/tiger_style.zig -- audit --head HEAD
```

Pass `--offline` (or set `TIGER_STYLE_AUDITOR_DIR` to a local `skills-zig`
checkout containing the pinned commit) to run the gate completely offline from
the verified local cache.

When using `--build-file` from another directory, specify compiler, cache and
local mirror paths relative to the directory you invoke Zig from. On a cache
miss, Git reads transport settings from the selected project unless you set
`PROTEAN_QUALIFICATION_GIT_SOURCE`. The query reads the configuration that
Git fetch uses in that checkout. A `GIT_CONFIG` override specific to
`git config` cannot redirect it.

For an explicit local mirror, the runner checks `GIT_ALLOW_PROTOCOL` if set.
Otherwise the selected Git tests file access against the empty staging
repository with the caller’s protocol settings and no URL rewrites.
The mirror fetch and its children can use only local files.

The compiler launcher runs in the project with the caller’s Git configuration
for both compilation steps. If the caller leaves `ZIG_LOCAL_CACHE_DIR` unset,
the runner provides a temporary local cache. It builds the auditor tests without
executing them, then runs the test binary with private Git settings. Some
tests clear their environment before calling Git. A temporary copy of the
Zig runner restores those settings and executes the selected Git for each call.
The final audit runs Git directly with the caller’s configuration and
repository overrides removed.
