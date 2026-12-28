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
checkout containing the pinned commit) to run the gate offline. The project
audit requires all needed objects locally, even after online acquisition of the
auditor. A partial clone with missing objects fails without fetching them.

When using `--build-file` from another directory, specify compiler, cache and
local mirror paths relative to the directory you invoke Zig from. For a local
mirror or an online fetch, Git reads transport settings in the selected project
unless you set `PROTEAN_QUALIFICATION_GIT_SOURCE`. An empty value selects
the invocation directory, following Git’s `-C ""` behavior. Both mirror and
online fetches stop if Git refuses the selected repository. Online fetches resolve
relative transports from that worktree's root, or from the selected directory
for a bare repository or plain directory. Git writes fetched objects and
refs into a separate staging repository. A `GIT_CONFIG` override specific
to `git config` cannot redirect the query.

An explicit mirror takes precedence over the cache. The runner honors
`GIT_ALLOW_PROTOCOL` if set. Otherwise Git tests file access in an empty
staging repository using the selected project's protocol settings without
URL rewrites. Only local files are available to the mirror fetch and its
children. Online acquisition can publish a verified checkout to the cache.
If verification rejects an existing checkout, the runner reports its path
and the reason. Offline mode stops there. Online mode leaves a dirty or
outdated checkout untouched and uses a fresh, verified temporary copy.
If Git itself fails during verification, acquisition stops in either mode.
A missing cache needs no such warning.
If another process publishes first, the runner verifies that checkout before
using it. Published directories follow the caller’s umask. If the cache cannot
be used for staging, the runner can verify a temporary export instead. It
chooses storage before fetching and still checks physical paths, modes and
bytes. A failed fetch or failed verification of the staged checkout ends
acquisition.

Shared checkouts require Git’s normal approval.
A repository cannot grant itself access through its
own configuration. During checkout verification and acquisition, the runner
keeps file-based directory approvals separate from command overrides.
The distinction matters throughout staging. A Git helper reading a local
mirror may see different approvals than the command checking out the files.
This applies even when a URL rewrite selects a local repository.

The compiler launcher runs in the project with the caller’s Git configuration
for both compilation steps. The runner builds the auditor tests without
executing them, then runs them in a private directory with private Git settings.
The directory holds the test binary and serves as the local compiler cache
when `ZIG_LOCAL_CACHE_DIR` is unset. It lives in the build cache or, for a
direct invocation, in Zig’s selected local or global cache. An installed
runner can fall back to executable temporary storage if that cache is unavailable.

Some tests clear their environment before calling Git. The test program sees
only the private directory on its search path, through a temporary symlink
if the path contains a colon. Its copy of the Zig runner restores private
settings and the caller's helper path before executing the selected Git.
The final audit runs Git directly with the caller’s configuration and
repository overrides removed.

A cold cache triggers an unattended fetch of the public auditor pin.
The runner disables Git and SSH prompts for that fetch and detaches the
fetch process from the controlling terminal when it can open one.
The shell keeps control of the pipeline. The fetch skips `GIT_ASKPASS`,
`SSH_ASKPASS` and `core.askPass`, including scripts that supply answers
automatically. Use a noninteractive Git credential helper or SSH agent.
If your setup relies on a prompt or an askpass script, use Git in your
own shell to obtain a local checkout containing the pinned revision,
then set `TIGER_STYLE_AUDITOR_DIR` to that checkout. The same verification
applies to downloads, mirrors and cached copies.

The foreground runner handles Ctrl-C by stopping its active command group
and cleaning up before terminating with the interrupt signal. A signal
sent to the runner alone does not get broadcast to other pipeline members.
The runner respects inherited settings that ignore HUP, INT or QUIT, so
a direct audit started with `nohup` can outlive the launching shell.

The runner waits for command groups to stop before releasing their files.
It buffers output until cleanup. A cleanup error makes the audit fail.
If the audit already failed, the runner preserves its status and output.
A command that exits with writers still active has two seconds to finish
delivering output. Overflow in the runner's command capture also starts a
two-second limit. The checkout verifier drains excess output through command
exit. Either excess output or missing EOF fails the run.
The runner sends TERM followed by CONT so a stopped command can acknowledge
shutdown. It allows up to two seconds before escalation.
A short interruption report keeps the command, status and
last 320 bytes of diagnostics. Long cleanup paths may be omitted.
Cleanup requires the runner to remain runnable and able to signal every
member of the command group. Helpers must stay in that group. Escalation
starts after the grace period. Cleanup waits for actual exit.
