# Praxis

An executable first slice of open computation in Zig 0.17.1. A caller can ask which components fit, choose one later, and resume with a reply that was unknown when the question was asked. The repository starts with a bounded Boolean language and a separate experiment with streams of arbitrary length.

All first-party work in this implementation plan uses Zig, including build logic, test drivers, independent oracles and benchmarks. Prefer the standard library and the Zig build system. Use Git for repository evidence and Wasmtime for WASI execution. Any additional dependency needs a demonstrated requirement. Keep upstream commands and fixture names as data. Run those programs with their own toolchains in their own checkouts.

## Try it

Use the exact compiler in `.zigversion` and Git 2.36 or newer. The host tools target 64-bit x86 and Arm Linux and macOS with the system C library. WASI replay also needs Wasmtime (CI pins 52.0.1). Once installed, these checks run offline.

```sh
zig build demo
zig build check test --summary all
zig build --build-file test/consumer/build.zig test --cache-dir .zig-cache
zig build bench
zig build wasm test-wasm
```

The demo compiles four promises and saves an open checkpoint. A second executable links only the data module, loader and dispatcher. It activates the choice, accepts a late reply, restores the result and checks duplicate and conflicting requests. `test-wasm` runs the same recovery program under Wasmtime with only the generated fixture directory preopened. The native tests use Zig’s build system to compare the recorded inventory. Both `check` and `test` use Zig’s tokenizer to check import direction, including multiline imports, and compare case files with the registered suites.

The separate consumer build resolves this checkout as a local Zig dependency. It gets `praxis` and `praxis_data` by their published names and runs the same consumer tests as `check`, including restoring a partial assignment before choosing the second converter and supplying a reply.

## One program, four contracts

Two independently supplied converters return one bit each. Their outputs are combined by XOR. Each converter is a pair in reply order, so 01 is identity and 10 is complement. Bit `2r + z` of the permission mask allows output `z` on reply `r`.

For 00 with mask 5 and 11 with mask 10 the only legal choice is 00. Inspection can merge those histories. Activating 00 and supplying reply 0 returns different bits, so a service supporting activation must preserve that distinction.

| Available operations | Open classes | Total classes | Raw edges | Emitted edges | Runtime bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| Inspection | 10 | 10 | 0 | 0 | 160 |
| Activation and late reply with replay | 37 | 69 | 2,560 | 690 | 6,034 |
| Also remove permissions | 37 | 69 | 3,584 | 966 | 8,242 |
| Also add permissions | 64 | 96 | 4,608 | 1,728 | 14,500 |

`bench` writes deterministic JSON Lines. `test-lineage` checks them against [the versioned inventory](test/fixtures/boolean-v1.jsonl). Each runtime is shared by its cuts. A serialized cut costs 126 bytes. The simulation uses one u32 per raw state. Its first 64 entries supply the 256-byte entry map. The detached encoder costs 320 bytes including that map and one shared plan identity. The counts exclude build scratch, executable code, allocator overhead and host records. They measure representation size only.

### Read or write a finite Boolean source

`language.boolean.Source.init(term, promise)` and `Source.restore(bytes)` produce the same checked value. The source holds neither a binding for the first hole nor the permission mask. Both are entry arguments. Pass the term and promise to `compiler.compile`, then admit the resulting runtime with the trusted identity before execution.

The [example record](test/fixtures/source-v1.json) encodes the XOR term with both edits enabled and both replies visible. The JSON wraps the hex bytes for inspection. The `PRAX` version-one source record uses kind 1. Its little-endian body starts with finite profile 1, Boolean form 1 and protocol 1–4, each a 16-bit tag. One byte selects visible replies by bit. A 64-bit instruction count precedes the [16-bit opcode tags](src/data/catalog.zig). There are at most 64 instructions. `source.freeze(&buffer)` writes into caller-owned storage of up to `Source.max_size` bytes.

`zig build test-protocol` checks that the independently encoded record and the Zig builder produce identical runtime bytes and entries. It also runs two other expressions, including `x(y(r))`, through the amendment protocol. Even with the same visible replies, the runner rejects one expression’s plan under the other’s identity. The reader validates the stack and rejects unsupported tags before compilation.

Before the runner starts, the verifier checks all 16 demands of the prepared offer against direct evaluation. It derives the expected binding from the requested expression, profile and reply visibility. Under inspection, changing visibility leaves all 10 rows unchanged. The verifier still rejects the other promise’s complete output, even when the plan and its identity agree with each other.

Run `zig build --build-file test/consumer/build.zig test -Dablate --cache-dir .zig-cache` to see why the independent check matters. In a private copy of the compiler the test disconnects each converter in `x(y(r))` in seeded order. The source and binding stay fixed. A demand changes from 5 to 9 and the checker refuses to issue the plan before allocating its rows. Adding `AND 0` makes the missing transfer unobservable. That version still compiles and answers a late reply.

To inspect the requirements before either component arrives, split compilation at the port.

```zig
var budget = p.data.DerivationLimits{};
const offer = try p.compiler.prepare(source.term, source.promise, &budget);
const menu = offer.port.bindFirst(x, allowed);
var product = try offer.compile(allocator, &budget);
defer product.deinit();
```

The offer owns the source, its binding and the joint demands. Keep the binding if a later caller must recognize this source. Compilation checks all 32 possible results by scalar evaluation before allocating rows. Each row uses the support selected from the four singleton questions. The checker separately compares the emitted machine with those scalar results. Both calls spend the same budget as `compiler.compile`. The detached runtime needs only the admitted table.

`Product.selected` records the 16 masks the compiler selected for those questions. Each bit names a single atom in order, so each demand has exactly one cover. The encoder checks the masks against the term before issuing an identity. For XOR with both components zero, deleting bit 0 changes the cover from 5 to 4. Permission 5 still covers both, but the verifier rejects the incomplete proof even with unchanged runtime bytes.

### Link independently supplied Boolean components

`language.boolean.port(term, allowed)` emits a complete offer before either converter arrives. A recipient needs only this offer and the two converter records. Every field after the four ASCII version bytes occupies one byte.

| Record | Fields in order |
| --- | --- |
| `PXP1` | Permission mask, then 16 demand masks in first-major order over 00, 01, 10, 11. Each demand selects one answer per reply. |
| `PXC1` | Slot (0 or 1), answer to 0, answer to 1. |
| `PXL1` | Complete `PXP1` record, two converter indices (4 means absent), reply (2 means absent). |

Open the offer with `Linker.open` and pass the instance’s hole, nominal and component bytes to `fill`. The first fill exposes the exact menu for the other hole. An empty menu means that no second converter fits. A refused fill leaves the same choices available. After both fills, `respond` accepts a late bit and returns the answer. Repeating the same reply returns the saved answer. A different reply fails with `Conflict`. The consumer in `test/consumer/boolean_link.zig` supplies literal records and restores a partial assignment after destroying the original linker.

Keep each linker at a stable address until all its handles expire. Opening or restoring creates fresh binders. Passing an existing nominal from the same live linker shares only the nominal. `freeze` copies values, and `restore` checks them against a trusted offer supplied separately from the saved bytes. Saved assignments are inert and copyable. They carry no identity or permission to settle live work.

## What changes when two choices can run in sequence?

`zig build test-context` includes packet 0 of *Least adequate context for an adaptive computation* (2.0, 26 December 2026). A caller can decrement a counter once after the first four returns (A) or twice after all twelve (B). Across 4,096 histories, each alternative alone needs 12 classes. A one-time choice between them needs 16. Keeping both options and adding the right to try A and then B needs 19. The test derives a one-bit supplement for the three ambiguous classes and checks what happens if its source disappears.

Two more examples show why a correct simulation can keep redundant state and why a chooser with one private bit cannot always implement a centralized decision. These are finite tests of the existing public API. They supply the experiments and visible histories explicitly. General program synthesis remains future work.

## Select a classifier after ingestion

Run `zig build demo-context` for a native example or `zig build test-context-wasm` to replay it under WASI. The producer saves two prefixes and exits. A second executable links only the data, loader and runtime modules. It knows the expected program identity independently of the snapshot.

```zig
const p = @import("praxis");
var limits = p.data.DerivationLimits{};
var image = try p.compiler.context.compileLate(alloc, .{ .tables = &.{ 193, 59 } }, &limits);
defer image.deinit();
const plan = try p.run.context.admitLate(alloc, image.bytes, image.expected, .{});
defer plan.deinit();
var state = p.run.context.Late.initial(plan);
try state.push(.b);
try state.push(.a);
try state.push(.b);
const answer = try state.finish(1);
```

The family is fixed before input. The selector is an ordinal supplied once at the end. Table 193 toggles on `a` and counts `b` when set. Table 59 counts odd positions and every even-position `a`. Each answers whether it counted at least twice. For `bab` selector 0 returns false and selector 1 returns true. Even with 193 alone, appending `b` to `ab` and `ba` gives different results.

Use one to 256 ordered table IDs, including duplicates. For `m = controls` (1 or 2, default 2), digit `m * letter + control` in base `2 * m`, least significant first, specifies the next control by its remainder modulo `m` and a match by its quotient. Start in control zero. Only the oldest-first identity generator is admitted. `compileLate` borrows the inputs during compilation, debits the supplied work budget even on failure, and returns owned finite profile-1 bytes. It explores reachable tuples, minimizes them and independently checks every edge and the distinguishing future of each class. An inconclusive search returns `Exhausted`.

The custodian supplies a trusted late-program identity to admission. The plan owns its decoded data and must outlive its states. Use `state.freeze(&buffer)` with `p.run.cut_size` bytes and `p.run.context.Late.restore(plan, bytes)` to resume. Give the modeled caller only push and finish. Zig fields and serialized cuts are inspectable by the custodian and copies are inert independent trials. A live settlement right needs a separate owner.

### Join independent streams in order

`zig build demo-context` runs two workers and passes their saved chunks and one shared program to a fresh consumer. It joins in both orders, appends `b` and selects table 193. The `abb` trial succeeds and the `bab` trial fails. `zig build test-context-wasm` repeats the recovery in WASI.

Here `plan`, `left` and `right` use all 256 tables in ID order, so selector 193 means table 193. In the earlier two-table example that same table has ordinal 0.

```zig
const index = try plan.prepareJoin(allocator, &limits);
defer index.deinit();
const scratch = try allocator.alloc(u8, index.maxLength());
defer allocator.free(scratch);
var joined = try left.join(right, index, scratch);
try joined.push(.b);
const accepted = try joined.finish(193);
```

The index proves that prepending either letter respects every reachable push. It owns a shortest predecessor tree for the program identity. The full family needs at most 17 bytes of scratch. Joining reads both chunks without changing them, replays a representative of the right chunk and returns a state borrowing the left plan. Both inputs must be open and come from identical programs. Separate admissions of the same image work.

A summary adequate for sequential processing can lose information needed for join. With table 59 alone, `a` and `b` reach the same class, yet prepending `b` makes their answers differ. In that case `prepareJoin` returns `JoinUnsupported` and sequential use remains available.

### Promise an ordered join before ingestion

When independently produced chunks must compose, select `compileLateJoin` before the workers start. Supply its trusted `JoinIdentity` to `admitLateJoin` with the normal admission limits and a derivation budget for checking the index. The returned owner contains `.plan` and `.index`. Deinitialize it after all borrowed states expire.

```zig
var image = try p.compiler.context.compileLateJoin(allocator, .{ .tables = &.{59} }, &limits);
defer image.deinit();
const owner = try p.run.context.admitLateJoin(allocator, image.bytes, image.expected, .{}, &limits);
defer owner.deinit();
var left = p.run.context.Late.initial(owner.plan);
var right = left;
try left.push(.b);
try right.push(.a);
var scratch: [2]u8 = undefined;
var joined = try left.join(right, owner.index, &scratch);
const answer = try joined.finish(0);
```

This contract uses the binding domain `Praxis/LateJoin/1`. The compiler reuses the online graph when both prepend laws hold. Otherwise it enumerates the distinct actions of chunks on all possible incoming states. A separate check follows every incoming state through every push and verifies that different actions have distinct effects. Table 59 needs five open classes for joining and four for sequential use. A worker must choose the promised representation before it discards any history.

The report counts raw states, refinement rounds and proof bytes for the online reduction. Its final states and edges describe the issued graph. Promising a join charges the online candidate to the frontier while the raw graph is still live, through verification and during any further refinement. The signature scratch is released before the candidate is allocated.

For a promised join with `n` open rows, `admitLateJoin` needs `7n + 2` work units for the index. The decoder checks the row budget before allocating plan storage. An exhausted index budget returns `Exhausted`. Independent format limits still apply to the entire image, including the terminal row.


The baseline is commit `b7d794d8071c5d8852baf9aa0f7f9a620d120857`, also the tree merged in `5209a47`. With Zig 0.17.1 on `aarch64-macos.27.4...27.4-none` in Debug, `zig build bench` produced the versioned inventory above, SHA-256 `1db38d6199928667050e27309fcf72d78512c56b8097b78d929e5221c790615f`.

### Measure the classifier families

Run `zig build bench-context -Doptimize=ReleaseSafe` for one JSON record per family. Each run feeds `bab` then repeats `a` to 65,536 inputs. It measures compilation, admission, updates, one freeze, the first restore on the admitted plan and 4,096 restore-and-finish trials. The timings are single-run samples. Outputs include the target, mode, binding, image digest and logical work.

| Family in selector order | Raw states including terminal | Open classes | Image bytes |
| --- | ---: | ---: | ---: |
| 193 | 6 | 5 | 280 |
| 193, 59 | 11 | 10 | 518 |
| All four one-control tables | 10 | 9 | 640 |
| All 256 two-control tables | 4,376 | 2,927 | 6,061,060 |

Each saved state takes 126 bytes. Share the immutable program across instances. The compiler report counts the peak frontier requested by discovery, refinement or verification, including overlapping scratch. Proof bytes count the allocated refinement descriptors and retained class maps at issue. Both exclude the emitted program, allocator overhead, stack and process costs. No proof map is needed at recovery.

The full family has 1,541 distinct immediate answer vectors. Allow one more input and that becomes 2,635. Two further inputs suffice to distinguish all 2,927 open classes for this family. The independent stream comparison checks every answer and both successors at all 4,375 reachable stream states. Other families can need longer distinguishing inputs.

### Accept a classifier with no shared size bound

Two words can agree for all 256 two-control classifiers and still differ at a position that a larger machine can observe. Use `p.run.word.Word` when the caller can supply an arbitrary finite descriptor after ingestion. The word owns the ordered input. Each nonempty append adds a chunk with one bit per letter, rounded up to a whole byte, plus a header.

```zig
const word = try p.run.word.Word.init(allocator, .{});
defer word.deinit();
try word.append("ab");
try word.append("b");
const rows = [_]p.run.word.Row{.{
    .{ .target = 0, .match = 0 },
    .{ .target = 0, .match = 1 },
}};
try word.begin(.{ .rows = &rows });
while (true) {
    const answer = try word.step(1) orelse continue;
    return answer;
}
```

`begin` checks and copies the entire descriptor. The initial control is zero. Each row gives one transition for `a` and one for `b`. The example counts matches on `b`. Each unit of fuel consumes one input from oldest to newest. A pending step returns null. After the single answer the cursor is finished. The cursor lives in memory and can pause between letters, including inside a chunk.

The allocator and optional `max_labels` and `max_states` bounds limit each instance. Invalid input, a rejected descriptor or a failed allocation leaves the previous prefix available. A successful `begin` commits the choice and closes ingestion.

Use one owner per word. Keep the allocator alive through disposal and borrowed inputs stable until the call returns. A synchronous allocator callback that calls `append`, `begin` or `step` during ingestion or classifier selection receives `error.Busy`. Once the answer is committed, the same calls receive `error.Finished`, even during descriptor release. Call `deinit` once, outside all operations and callbacks. All aliases expire when disposal starts.

### Send a message before the decoder learns its input

`compiler.context.compileSupport` derives a deterministic one-message program from a rectangular list of possible answers. The sender sees a row. The receiver has the message and an authorized column, supplied separately after encoding. A null cell means that world cannot occur. Each row must have at least one possible world.

```zig
var solution = try p.compiler.context.compileSupport(allocator, .{
    .columns = 2,
    .answers = &.{ 0, 0, 0, null, 0, 1 },
}, .payload, &limits);
defer solution.deinit();
const message = try solution.table.encode(2);
const answer = try solution.table.decode(message, 1);
```

The row order is A, B, C. Merging A with B works, and merging B with C works. Merging all three would give conflicting answers at column 1. The result is `.no_least`. The table still executes a sufficient encoding. Its witness identifies the conflicting column and the path. Each `witness.encode(step, row)` gives a feasible encoding merging just the pair at that step. These witness encodings use their own message numbers. Use only `table.encode` with `table.decode`. Replacing the null with zero makes a least encoding possible.

`max_pairs` bounds the distinct row pairs available to each operation. Compilation reserves the full set of unordered pairs. Standalone verification of a least table needs that set only when the table has more than one message. Checking a conflict path counts its adjacent pairs and the conflicting pair at the endpoints.

The `.payload` order compares messages alone. The `.joint` order compares the message together with the column over reachable worlds. The checker verifies all supported answers and the absence of extra decoder entries. It also verifies the requested order's leastness or the entire obstruction. These claims apply to one deterministic exchange with this fixed support.

Input storage may be released after compilation. The solution owns the row labels, the decoder entries and any conflict path. The caller must preserve the authorized column source until decode. A message and column that no row supports produce `UnreachableInput` at the API boundary. That error supplies no additional observation inside the model.

### Retain just enough to refine an old observation

Pass `compiler.context.compileRefinement` the old and target observations of every reachable history. The encoder must have access to both observations at save time, except where the old observation alone already determines the target. The compiler checks the distinct pairs and assigns labels in increasing target order **within each old class**. A label has meaning only with that old class and that table.

For the once-only choice between A and B, 13 of the 16 old classes already determine the result of permitting the sequence. The other three each admit two targets. The reachable joint image has 19 pairs. Reusing labels 0 and 1 across the three splits suffices because the decoder also retains the old class.

- Call `table.save(old, target)` before losing the supplementary observation. A singleton returns null. If the observation was withdrawn, `save(old, null)` succeeds only for a singleton.
- Keep the label with the old class. After discarding the histories, call `table.resolve(old, label)`. A split with no label returns `MissingSupport`. An extra label on a singleton is invalid.
- The solution owns the image and may outlive the input pairs. Release it with `deinit` after the last use of its table.

This computes the supplement relative to the given complete support. If the encoder can see only a projection, use the side-information problem above. The tests derive both observations from the same 4,096 histories and check every observation bit independently.

### Choose a route before observing private inputs

`compiler.context.compileRoutes` takes a two-site protocol. The source owns bit `f` and the site owns bit `d`. The caller chooses a route before seeing either bit. The compiler derives a decision game from the lane expression and each permitted disclosure. All worlds with the same local observation must use the same decision. The protocol must explicitly permit a public lane receipt.

The caller supplies grants and credits to `plan.offers`. The three grant bits authorize reading the site bit (1), sending the source bit (2) and delegating the choice to the site (4). A read can be reliable, deniable, mandatory before any other route, or absent. A denial spends the read price without revealing the site bit. A send includes delegation. Each returned route carries its chooser program for acceptance and, when applicable, its continuation for denial.

For a lane equal to `f XOR d`, the default prices produce these minimum requirements.

| Read policy | Minimal bundles |
| --- | --- |
| Reliable | Read with one credit, or send and delegate with two |
| May deny | Send and delegate with two |
| Try first, may deny | All three grants and three credits |

With all grants and three credits, an optional deniable read and a direct send both remain available. `plan.minima()` compares resource requirements separately. To run the selected outcome, give `decision.choose` the chooser’s own bit and exactly the permitted disclosure. `decision.belief` reports which worlds remain possible from the same inputs. No joint world index is needed at execution.

The finite model assumes two independent bits, public route selection, a single read attempt and the declared reliable delegation channel. It does not enforce physical delivery or custody of grants.

### Commit with private inputs

`compiler.context.compileRound` takes a nonempty four-bit set of worlds and a four-bit goal. Bit `2*a+b` specifies whether that pair of private inputs is possible and the required XOR of the two outputs. The result lists every winning assignment as a bit in `winners`. For assignment index `i`, A chooses bit `a` of `i`. B chooses bit `2+b`, or bit `2+2*b+x` when A discloses its choice `x` before B commits. Disclosure afterward leaves B's original decision unchanged.

```zig
var limits = p.data.DerivationLimits{};
const source = p.law.context.Round{ .disclosure = .early };
const result = try p.compiler.context.compileRound(source, &limits);
if (result.winners == 0) return error.NoJointProgram;
const pair = try p.compiler.context.projectRound(source, @intCast(@ctz(result.winners)), &limits);
const x = try pair.a.choose(1, null);
const y = try pair.b.choose(1, x);
std.debug.assert(x ^ y == 1);
```

The default target is `a AND b`. Across all four worlds the sealed and late cases have no winner among 16 programs. Early delivery permits two of 64. A custodian selects one joint program before either input arrives. The custodian uses `projectRound` to check which observations the joint strategy can reach. An unreachable observation fails, and a short search budget returns `Exhausted`.

`compiler.context.issueRound(source, index, &limits)` checks the selection and returns A's and B's programs by value. Use each image's `bytes()` and trusted identity while the pair lives. Each actor image covers the public round, its role and that role's own policy. Holding one policy fixed while changing the other leaves the entire local image unchanged. In particular, when B can receive a disclosure for a given input, its local program handles both values of `x`. Omitting one branch could reveal A's strategy.

Keep each program, identity and saved cut as private as the policy itself. The trusted custodian holds the winning index and all expected identities. Give each actor only its own program. Supply the two private inputs separately and disclose only A's actual choice at the declared time.

Early disclosure adds a private `delivery` program for the custodian. Admit it with its own expected identity and start at class zero. Submit each command for B to this program first. On output 2 refuse without forwarding. On 4 advance the custodian cut and forward the command to B. B waits for the first permitted disclosure. A repeated early delivery is refused, even for the same bit. In a late round, notice after commitment cannot change the decision. Repeating a committed local input replays the answer.

Save and restore the custodian cut together with both actor cuts using their respective identities. Reject the whole restore on any mismatch. The issuer leaves before the trials. The custodian runs all three programs locally in separate processes for early rounds. These trials assume reliable delivery and stop on transport failure.

Run `zig build test-round` to compare a literal oracle, an independent full-history dispatcher and separate processes for the two admitted programs. It tries A first, B first, both parked and restored execution. It also checks all 8,720 commands from reachable local histories after restore, including the continuation after every refusal or wait. These are inert trials with a trusted coordinator. The protocol does not establish live ownership.

### Pause arithmetic on a large natural

`run.context.Natural.start(.increment, input, scratch)` starts one operation on little-endian `u32` limbs. Zero is empty. A nonempty input must have a nonzero top limb. The other operation, `.pred0`, leaves zero at zero. Input and scratch must be disjoint.

Call `cursor.pump(&fuel)` until it returns a slice. Each unit processes one input limb or appends one carry limb. Either operation on zero costs one unit. A null result means the same cursor has more work. Keep the input stable and the scratch buffer private until completion. The result borrows scratch. On `ShortOutput`, the original value is intact and a new cursor can retry with more storage. These pauses are internal to the arithmetic operation.

### Use naturals inside a guest

The [guest arithmetic examples](test/cases/context_limbs.zig) build arbitrary naturals with `zero` and `prepend`. Given a natural high part and a low `u32`, `prepend` returns the high part times 2³² plus the low limb. `increment` and `pred0` produce new values. `is_zero` and `odd` return bits. Copies keep their old value when a guest writes through a `natural_cell` alias.

Set `Capacity.records` for all constructed naturals, products and names. Set `Capacity.limbs` for the total stored digits. It defaults to zero. Each zero uses one record and no limbs. Construction costs one instruction. Prepending also costs one step per copied high limb. Increment and predecessor use the arithmetic cursor above. Partially written limbs stay private until completion. On `NoSpace`, retry from the prior trial or a fresh guest with larger capacities. Dispose of a protected body and finish its duties before restarting.

A natural in an observed record borrows its digits from the run. Copy them before advancing or releasing it. Trials count a shared natural once. A fork copies only reachable values into its own reservation, one step per record and one per limb. A checkpoint stores a little-endian limb vector per natural node. Restoration checks lengths, canonical form and total limb capacity before reserving storage.

### Check a private counter operation

Pass an admitted program and the block of a closure over one natural cell to `compiler.context.classifyOffer(program, block, &limits)`. It follows local calls, aliases and conditional transfers. The [examples](test/cases/context_offers.zig) check three behaviors. All return false.

- `up` takes false and increments the cell.
- `visit` calls the supplied bit callback with false, then calls it again with false if the cell is now odd.
- `down` decrements a positive cell, calls the callback with false and increments the value it leaves only if the cell was zero on entry.

The [primitive rules](src/law/context.zig) check Boolean operations, cell access and unary natural instructions at compile time. The evaluator in [calls.zig](src/data/calls.zig) requires admitted operands and live slots and cells. Both the detached runner and the classifier use it. Increment shifts a value by one. Predecessor leaves zero alone and shifts a positive value down by one. Each [cursor](src/run/natural.zig) step satisfies `input digit + signed carry = output digit + 2^32 × next signed carry`. Summing across the limbs cancels the intermediate carries. A final positive carry adds a digit. A leading zero from subtraction drops out.

The runner and classifier also share the rules for calls and returns. A call saves the caller’s position until the callee returns. A taken branch reuses the current frame, keeps its capture and passes the block result as the argument. The guard only selects the branch. On an ordinary return the caller receives the value in the pending slot and advances once. The runner checks for an intervening handler before that return. The classifier supplies a symbolic response when the callee is the caller’s callback.

The classifier keeps the origin and shift of each value. A positive entry can be any `1 + x`. The first callback can leave any `2y + p`, with parity `p`, and the second can leave any `z`. For `down`, the callback must see `x` on positive entry and zero otherwise. The final cell must contain the first callback’s value plus one exactly on zero entry. This comparison allows a guest to skip a redundant write at zero. Unknown facts and unsupported compositions leave the literal guest available.

Each callback can return either bit and leave any natural in the cell. If it diverges, the claim ends at that call. Use these results only when arithmetic costs and storage failures are private, and callbacks return normally or diverge without inspection by another party, nonlocal exits or capture across the service boundary. Establish shared cell identity across offers and permission to invoke each one separately.

Keep the literal program on `Unsupported` or `Exhausted`. The [analysis](src/derive/offer.zig) checks zero and positive entries. For callback operations it also varies the first callback’s resulting parity and both reply bits. Each assignment uses up to 32 frames, 256 slots, 256 local closures and the smaller of 4,096 steps and `max_edges`. The symbolic stack counts toward `max_frontier_bytes` and the entire search shares one work budget.

### Compile a periodic observation of one natural

`compiler.context.compilePeriodic(allocator, source, &limits)` takes an already lowered [description](src/data/periodic.zig) of private returns, allowed calls and a nonempty repeating read word. A site consumes its low flags first. The final site has width zero. A grant replaces the remaining budget on entry to a later site. A nested call spends one unit, decrements if possible and owes an increment on return exactly when it entered at zero.

The [builder](src/derive/periodic.zig) represents every possible number of increments with a finite prefix and a repeating suffix. The [checker](src/check/periodic.zig) replays each equation directly and checks by refinement that every proposed cell is distinct. It issues only cells reachable from an entry at zero. Use `proposePeriodic` and `verifyPeriodic` separately to inspect that proof. Keep inputs stable during each call. Keep the returned slices intact until release. Release the proposal with `deinit()` and the checked machine with `deinit(allocator)` in reverse acquisition order.

With either standard fixed-buffer allocator, `proposePeriodic` reserves the entire unused tail while building the proof and keeps the proof on success. `compilePeriodic`, `compileReturns` and `compileChoice` hold that reservation through verification and keep only the final machine or refinement image. All four restore the previous position on failure. Release results in reverse order while the buffer is idle to recover their space.

On the thread-safe interface, a competing compilation or direct allocation can get `OutOfMemory` until the reservation ends. Retry after the buffer is available, or give concurrent users separate buffers. Zig 0.17.1 adds the request size and alignment padding to the cursor before checking capacity. Serialize direct allocations with all four operations unless both the buffer’s end address and its length plus the request and padding fit in `usize`.

Select `machine.entries[flags]` once. A `run.context.Periodic` needs only the selected state and `machine.cells`. The caller can then step with `up`, `down`, `ret` or `read`. A refused move leaves the state unchanged. For two cells of the same public sort, `distinguishPeriodic` writes a separating sequence into caller scratch or returns null for the same cell.

The read period is at most 255. Pending flags plus available calls at each site may use at most 30 bits. The pair, edge and state limits bound hidden rows, stored row entries and distinct cells before reachability. Proof and frontier limits count logical bytes. Work and cancellation cover construction and checking. Run `zig build demo-context test-context-wasm` to replay a trusted fixture in separate native and WASI consumers with the entry map and proof removed. These [experiments](test/cases/context_periodic.zig) start after lowering. Restoring an interrupted command requires separate evidence.

### Recover the private returns of a captured guest

`compiler.context.compileReturns(allocator, trial, initial, windows, &limits)` reads the call chain of an inert trial at a repeatable inner request. The [example](test/cases/context_pending.zig) installs twelve decrements in reverse return order. Each saved branch decides whether its return still owes an increment. The compiler checks the call and return programs, the shared location, and the calls that interrupt private cleanup. The location must hold zero at the inner request. This profile accepts up to 30 pending decrements subject to the periodic limits above.

Supply the initial budget and one window per client in execution order, starting with the inner client. Each window names the actual client block and declares its allowed decrements and optional entry grant. The compiler derives the intervals between clients. An unsupported transfer or mismatched client leaves the trial available for literal execution.

Keep the admitted program alive and the returned map immutable. The map’s `select(trial, &limits)` uses another capture of the same path to produce a state borrowing the map’s cells. Dispose of the map with `deinit(allocator)`. The private return path and entry table stay with the issuer. Run `zig build demo-context test-context-wasm` to replay the projection in a separate [consumer](test/consumer/periodic_recover.zig) after the issuer exits.

This projection covers private normal returns under the declared client protocol. The caller must establish client rights, the correspondence of client actions to the protocol, and that cleanup is silent and completes within the available resources. The map covers all flag assignments. A claim that every class is necessary also needs evidence that the assignments are reachable. The replay fixture uses a fixed public script. An interrupted arithmetic cursor or a live obligation needs additional state.

### Translate after the decision point moves

`compiler.context.compileChoice(allocator, left, right, target, &limits)` checks the three return maps describe one path. It pairs the original alternatives with the target for every pending assignment and verifies the resulting refinement. Keep the maps alive and immutable until `choice.deinit()`. This describes full assignment support. The [guest test](test/cases/context_pending.zig) reaches all 4,096 assignments and checks the image again against literal trials.

While the original trial is available, call `choice.prepare(trial, grant, &slot, &limits)`. The trusted issuer supplies the authorized right, revision and retention policy. A right identifies one choice of maps and decoder. Only split classes stage a label. The slot then holds just that label and its scope, grant and status. Keep each slot stationary for the lifetime of its reservations. If another operation holds the slot, retry on `Busy` with the current owner state. A cold trial has no original request identity and can only compute an inert image.

For a split class, commit the reservation against the owner's current scope before erasing the source. Keep the source on failure. Withdrawal before commit cancels the reservation. Once held, a guaranteed label must stay available for the lifetime of the slot. An optional label can expire. Use `obtain` with the original permit and an independently held scope at the decision point. These checks apply within one trusted process. Durable ownership, privacy of lookup traffic and recovery across owner failure need separate support.

Start `run.context.Periodic.Conversion.init(cells, table, old, scratch)` with the checked target cells and their matching refinement table. Supply exclusive scratch for one cursor per possible target of the original class. Keep the cells immutable and the scratch disjoint from the table and cells. Keep the cursor storage private until the conversion is complete. The table can be released after initialization. Storage and work per command are bounded by that initial width.

Call `follow` once per accepted command in order, supplying the actual result of each read. It advances the possible target cursors without calling the service. A missing transfer or impossible read leaves the entire conversion unchanged. If an old operation has no translation, keep the old service and abandon this conversion. Skipping an operation would put it at the wrong cut.

Use `resolve(null)` when the remaining cursors agree. Otherwise supply the original conditional label with its provenance checked by the owner. The label selects the current cursor even after intervening commands. This inert operation establishes neither the origin of the label nor authorization for a change. The [choice experiment](test/cases/context_pending.zig) compares three policies on the same twelve suspended guest calls.

### Keep a captured reply through interruption

Use `host.context.Resident.openDialog` with an issued program and a stationary resident. Keep the program and allocator alive through `session.close(handle)`. This local owner accepts linear bit requests. It excludes nested requests, observation instructions and cleanup duties.

Read `view` and pass its ticket to `pump` or `dispatch`. Private ticks change the engine epoch even when the guest revision stays fixed. At an offer, one dispatcher obtains the attempt. Pass that attempt to the adapter once and keep it through settlement. A missing response leaves the attempt unresolved and blocks another dispatch, transfer or close.

Call `capture` with the same attempt and original byte. On `Busy`, keep both and retry capture without dispatching again. Give `apply` one unit of fuel to project the byte. Values outside 0 and 1 produce a rejection receipt and leave the ticket in phase `.failed`. Check the phase even when the event is `.paused`. For a valid bit, one more unit delivers it. After a short budget the projected bit remains available. An identical retry under the current handle recovers the last receipt until another settlement or close.

Transfer an offered or returned session with its current ticket and handle. The new handle replaces the old one. Use `transferReceipt` with the new handle and the prior ticket to recover the transfer result until the next transfer or close. Close can discard private work or an unsent offer. The [resident tests](test/cases/context_resident.zig) race two dispatchers and exercise reentry, withdrawal and retries. Process loss requires separate durable custody.

### Reply to an interrupted guest

`run.context.Cursor.begin` takes an admitted literal program, a captured guest cut with its independent expected point, and one nonnested bit reply. Supply the nonzero command identity, reply, initial epoch and execution capacities. Admission copies the cut, restores the trial in canonical discovery order and reserves the branch. Keep the program alive. Use each cursor from a single caller, including during allocator callbacks. Private ticks copy the graph, apply the reply and execute the guest through its next visible event.

Use `pump(&fuel)` to advance. Zero fuel leaves a private command unchanged. Each tick advances the epoch without wrapping. After a pause, `checkpoint` saves the [profile 2 engine record](src/data/catalog.zig). At the first event, borrow the dialog once via `continuation()` to handle the event and continue. Release only the cursor with `deinit()`. On execution error discard the private branch and retain the original cut and reply.

The engine record uses deterministic replay. Its private state is encoded by the original cut, command, capacities and exact number of literal steps. No intermediate output can occur. It can cost as many replay steps as the work already performed. Bound the bytes, guest capacities, graph scans and replay work during synchronous admission.

For a shared physical allowance, pass the same fuel counter to `Limits.replay_fuel` and `pump`. Both decoding and restoration need enough fuel for the declared replay before starting it. They charge the actual replay steps even on failure. They preserve the saved epoch. Track source charges, admission and storage separately. Without this counter only the per-call `max_steps` ceiling applies to replay.

`decodeInert` checks a proposed record with no freshness claim. `restore` additionally requires an independently held point, including the engine version, command input, epoch, step count and complete record digest. Neither grants live ownership. The [detached receiver](test/consumer/cursor_recover.zig) runs after the producer exits on `zig build demo-context test-context-wasm`. The [byte fixture](test/cases/context_trial_cut.zig) covers altered records and nearby valid endpoints.

### Call a closure after its creator returns

The [two-call example](test/cases/context_calls.zig) builds ordinary blocks with `data.context.calls`. A factory returns a closure over a private cell. Calling the closure through an alias sees the first call’s write. Calling the factory again gives a separate cell.

A [callback cell](test/cases/context_cycles.zig) holds a closure of a particular signature. Use `fresh` with a closure, then `read` once to save that callback or just before each call to select the current one. Writing a replacement through any alias leaves saved callbacks and suspended calls intact. A callback can capture its own cell. The run retains each cell and closure once, including cycles, and reserves one value per cell.

Pass a closed `Program` to `check.context.CheckedProgram.admit`. It checks every block, including unused and recursive targets, and owns a copy of the admitted instructions. Signature indices belong to this program. Each block receives one argument, an optional capture and one new slot per instruction. A true branch passes the result and capture to another block in the same frame. A false or absent branch returns to the caller.

To identify the source after releasing it, use `CheckedProgram.admitBound(allocator, program, limits, contract)`. Supply canonical bytes for the normalized promise, rules, observations and semantic dependencies. The checker binds those bytes and the admitted source under `Praxis/Open/1`. It expands shorthand imports to bit replies and retains the distinction between two programs that differ only in unused code. Compare `binding()` with an independently retained expectation. Ordinary admission returns a null binding. A matching source binding alone cannot identify a runtime image or authorize a restore.

Use `CheckedProgram.issueRuntime(allocator, program, limits, contract, max_bytes)` to issue the literal runtime too. The limit includes the 48-byte header. The runtime contains each shorthand import explicitly. The admitted program keeps just their count and shares one reservation with the runtime. Save the identity from `runtime().?` separately from the bytes. The program owns the bytes until `deinit()`. The [profile 2 record](src/data/catalog.zig) places types, constants, handler instructions and exits inside the signatures and blocks. The rule catalog body contains the two-byte profile followed by the contract’s canonical rule bytes. The support vector contains the declared dependency bytes.

An offline resolver uses `issueRuntime` with its own program and contract, then calls `resolver.verifyRuntime(received, expected)`. A resolver created with `admit` or `admitBound` returns `NoRuntime`. Only the complete canonical record for that code and the independently supplied binding and runtime digest can match. On success use the resolver’s program. The [fixture](test/cases/context_admission.zig) replaces the identity function with a constant and recomputes the record digest. Even that replacement fails. This check does not decode new code, restore a suspended trial or grant permission to execute it.

A consumer with only the runtime calls `check.context.admit(allocator, bytes, expected, limits)`. Supply the binding and digest from a trusted issuance and keep the input stable during admission. Before allocating, the reader bounds the input and table sizes and checks every instruction directly from the bytes. It can revisit earlier rows to resolve references. The admitted program owns a copy of the image. The program, decoded tables and image share one reservation. The [standalone consumer](test/consumer/guest_recover.zig) erases its input buffer, chooses an import name and answers the guest after the [issuer](apps/guest.zig) exits. Run it with `zig build demo-context` or `zig build test-context-wasm`.

Use `run.context.Guest.start` with the admitted program, a Boolean input and capacities for frames, value slots, closures and cells. Keep the program alive until all its guests are gone. Admission, allocation and disposal are synchronous. Each `pump(&fuel)` charges one unit per attempted instruction, transfer or return. It returns `null` while paused and the final bit once. A call reserves the callee’s slots alongside its caller’s. Returning releases those slots. Cells and closures live until `deinit`. On `NoSpace`, discard the private run and restart with larger capacities.

This path executes the literal blocks in memory. It has no external effects, host callbacks or specialization. Discarding a suspended run needs no outside cleanup.

The checked program and each guest need one contiguous allocation apiece. Admission checks slot types before reserving storage. It keeps a bounded cache per block and follows earlier instructions on a miss. Repeated distant references can take quadratic time in the block length. Keep the source and bindings stable until the call returns, including during allocator callbacks. Each reservation, including padding, is limited to `maxInt(usize) / 4` bytes to leave room for allocator growth. Larger requests return `OutOfMemory`. Zig 0.17.1 checks ownership on release and resize using the end address of the entire single-threaded fixed buffer. If that address does not fit in `usize`, Praxis returns `OutOfMemory` before reserving through it, directly or as the child of an arena. For a thread-safe fixed buffer, the reservation plus the buffer length must also fit in `usize` because another allocation can advance the cursor.

When sharing a fixed buffer, serialize allocations and release guests in reverse order before releasing the program. Each release restores the previous buffer position, including any padding. A failed admission or start leaves the buffer at its original position.

Give Praxis exclusive access to a direct Zig 0.17.1 `ArenaAllocator` during admission and startup, including through any allocator callbacks. A malformed program or insufficient entry capacity fails before touching the arena. Praxis first checks for room in the current node and tries to grow it in place. If needed, it reuses a spare node or asks the backing allocator for a new one. Only then does it advance the cursor. A failed reservation leaves the space available for a smaller request. Successful allocations follow the arena’s usual release rules. Keep the arena alive until all programs and runs using it are released.

Other allocators, including wrappers and arena backing allocators, must handle the sizes passed to them and remain usable after `OutOfMemory`. A wrapper that hides an arena must provide its own recovery guarantee.

### Let the guest choose an operation

Declare imports with `Program.replies`, one `.bit` or `.byte` per site. For all-bit programs, `operations` supplies the count. Ordinary admission stores that count without expanding it into per-site reply types. Admission checks the request site, bit payload, reply type and permission on calls and transfers. `run.context.Dialog.start` copies one 16-byte name per import. Two sites can use the same name. The [guest example](test/cases/context_requests.zig) changes its second request according to a captured bit and the first reply.

Use one caller per dialog. `pump(&fuel)` pauses, presents a request or returns the final bit. The guest chooses the site and evaluates the payload once. While waiting, another pump returns the same request for free. `reply(request, bit, &fuel)` spends one unit to accept a matching reply. With zero fuel it returns false and the reply remains open. A stale or changed request leaves the current choice intact. Keep the admitted program and allocator alive through `deinit`.

Starting a dialog or forking a trial reserves one generation, even with no imports. The first exposed request or handler attachment spends the generation permanently so that old replies and attachments stay distinct. Discarding the run before either event releases the reservation, including after `NoSpace`. Each loaded runner has `maxInt(usize) - 1` generations. A start that needs a generation returns `CounterExhausted` when all are reserved or spent.

These are inert exchanges. The occurrence is local to the loaded runner and grants no permission to send. There is no external dispatch, provider refusal protocol, rebinding or durable recovery on this path. Discarding a private run is always allowed.

### Handle an operation inside the guest

The [nested handler example](test/cases/context_handlers.zig) installs the same clause twice with different captures. A signature with `performs = true` requires its caller to supply a local operation on a bit. The reply defaults to a bit. Set `perform_result = .byte` for a byte reply. Calls and branch transfers carry that binding. Use `handle` to supply a fresh one to a body. The clause runs with the enclosing binding, so its own `perform` can reach a different recipient. A local handler gives neither the body nor the clause permission to make external requests.

The [linear example](test/cases/context_linear.zig) stores a byte in a cell and another in the outer operation. The caller later chooses whether to use each value or a literal. Nine of the 16 combinations give the pair (42, 37). Four maximal independent sets of prefix and suffix choices cover those nine cases, and every set is necessary. Requiring the guest to perform the outer operation leaves three matches.

The operation clause can suspend. Its eventual return fills the original `perform` slot once. The body then continues under the same installation. The saved frames stay in place until return or private disposal. The guest cannot store or duplicate this resumption.

By default `handle` returns the body result unchanged. To transform it, set `on_return` to an earlier closure slot. The closure receives the body result and supplies the answer of the whole handler. It runs under the enclosing binding, so its operations reach that recipient. Like any other guest call it can suspend. The [return example](test/cases/context_return.zig) checks which handler receives the operation.

### Try two answers after a single prefix

In [the trial example](test/cases/context_trials.zig), the guest marks one request `repeatable`. At that request the caller can reply normally or call `dialog.capture(request)` once. Capture freezes the dialog. Keep it alive until its last branch is gone. Ordinary requests refuse capture and still accept their reply.

Call `trial.fork(allocator, answer, capacity)` for each answer. The new dialog reserves private storage synchronously. Its first pumps copy one name, record, limb, location, closure, initialized slot or frame per unit of fuel and spend one unit supplying the answer. The prefix never runs again. A branch preserves aliases, cycles and handler bindings inside its copy. Each branch has its own writes and fresh request identities. Discarding a partial copy leaves the trial usable.

Only reachable cells, closures and records cross into the branch. The program and imported operation names stay fixed. Forks cannot send externally or transfer live rights.

### Change the receiver inside a trial

Use `dialog.pumpObserved(&fuel)` to see which handler received a local operation. A `performed` event reports the selected clause block, payload and installation identity after entry and before the clause runs. Continue pumping without a reply. Two uses of one installation share its identity. Reinstalling the same closure or forking the trial gives a fresh identity local to this runner. Direct calls emit no such event. Ordinary `pump` passes through these dispatches with the same fuel cost.

A `handle` instruction may offer a range of earlier closure slots as `successors`. Each offer costs one unit of the admission operation limit. Each offer must take a bit, return the same type as the original clause and be callable outside this handler. When a repeatable request pauses the body, `trial.forkUnder(allocator, answer, index, capacity)` selects a zero-based offer from the installation visible at that request. An absent or out-of-range choice returns `NoSuccessor`. Ordinary `fork` preserves the current clause.

Inside an operation clause, the ambient handler is the enclosing one. To choose a successor for the suspended operation instead, declare `successor_target = .performer` on a repeatable request. The direct caller must be paused at a local `perform`. A direct function call or an intervening call cannot supply that choice and selecting one returns `NoSuccessor`. The active clause finishes outside the handler as before. The next operation in the resumed body reaches the selected clause. The target applies only to explicit successor choices. A one-shot request with this target fails admission with `OneShot`.

The [receiver test](test/cases/context_successors.zig) yields after the same reply, then performs in a nested call and again in its caller. Both reach the selected clause. Its own operations go to the outer handler. A direct call through the old closure still reaches the original code. All final answers agree, so the test checks each request as it happens. This example uses in-memory trials with a fixed identity return clause. Shallow resumptions with a change of result type remain open.

The [route test](test/cases/context_trial_routes.zig) observes the original handler receiving `start` and captures the request in its clause. After the yield, `propose` uses the same capability under HX or HY. In each of three worlds, one route is unavailable. Each receiver asks about its own route and chooses among X, Y and Z using the state supplied at the yield. The guest graph runs 16 schedules per world, covering both invocation orders, all pairs of state bits and both continuous execution and a cold restore between invocations. It checks the question itself even when both receivers choose the same route.

The same test compiles a finite suffix for each world. With X or Y unavailable, state zero gives both receivers the same route. State one separates them, so even the final-answer plan needs two distinct ready states. Observing the receiver makes state zero sufficient to tell them apart. Each plan runs all eight schedules twice, once continuously and once with the plan released, readmitted and restored from the saved start between calls.

### Restore a captured trial

For a top-level trial backed by an admitted runtime, use `trial.checkpoint(allocator, max_bytes)`. Keep the resulting `point` separate from the bytes. Release the saved record with `deinit()`. The [cut](test/cases/context_trial_cut.zig) records the pending operation, import names, initialized slots, handler installations and reachable cells and closures. Frame dispatch records carry explicit catalog tags so the wire record parses structurally without the program. References preserve aliases. A nested trial still needs its parent.

`Dialog.Trial.decodeInert(allocator, program, bytes, limits)` checks a candidate without selecting a recovery point. To use a particular trial again, call `Dialog.Trial.restore(allocator, program, bytes, point, limits)` with the expected runtime identity and cut digest from the trusted checkpoint. Use `restored.trial()` for fresh forks. Keep the program and restored trial alive through the last fork and release them in reverse order. Restoration reserves the run and validation workspace together and returns the temporary space when the allocator supports shrinking. It grants no external authority.

A suspended operation keeps the clause it entered. If a fork selects a different receiver for the next operation, the checkpoint also records the earlier slot. Inert decoding checks that the saved call follows that clause with its original capture and that the clause could already have selected a successor. Only the trusted point identifies the actual history.

### Run a trial inside a one-shot caller

`Dialog.startLinear` keeps the whole caller single-use, even at requests marked repeatable. A request can name a `nested` block that takes the bit payload and returns a bit. The block must be closed and cannot require an outside handler. The request cannot also offer a computation or allow capture.

When `request.nested` is set, use `parent.beginNested(request, allocator, capacity)`. This synchronously copies the names into a separate dialog with its own slots, cells, closures and frames. The parent reserves the request before calling the allocator, so a second start during allocation returns `ChildPending`. A failed start leaves the parent ready to retry. Keep the parent alive throughout the call. A successful start parks it until `parent.join(request, child, &fuel)` accepts a finished child or a branch of that child. A single unit of fuel selects its result. Neither restarting the child nor supplying a raw reply can complete the same request.

The [nested trial](test/cases/context_nested.zig) lets a losing branch finish copying after the parent returns. Keep the captured child alive until its last branch is gone. If no branch can finish, discard the parked parent and its children. These dialogs have only private storage and inert requests. External cleanup duties and suspension during cleanup remain open.

### Resume without the current handler

Set `allow_shallow = true` on a handler to let a pending request resume outside it. The body must already fit the enclosing effect permissions. Its raw result must have the same type as the handler answer. These conditions let the caller use either result.

Use `dialog.replyShallow(request, response, &fuel)` for a single reply or `trial.forkShallow(allocator, response, capacity)` for a private branch. Supply a bit with `.{ .value = bit }` or run the offered computation with `.{ .compute = input }`. Both paths skip the visible handler’s return clause and forward remaining operations through the enclosing binding. This also applies inside the offered computation.

The [nested example](test/cases/context_shallow.zig) preserves intervening handlers. A direct reply spends one unit to accept the response. Each later pump step inspects one saved frame until the change is complete. Copies make that change while copying each frame. A refused reply leaves its request open.

Guest blocks can pass unsigned bytes through calls and handlers. Use `byte` for a literal and `bit_at` to read one of its eight bits, starting at the least significant bit. The [resume test](test/cases/context_byte.zig) observes the intermediate result in the caller. Shallow resumption gives the body's 42. Deep resumption gives the return clause's 99.

Check `request.reply_kind` before responding. For a byte site, use `dialog.respond(request, .{ .byte = n }, &fuel)` or `trial.forkReply(allocator, .{ .byte = n }, successor, capacity)`. A null successor keeps the current installation. The same response works with the shallow methods. A type mismatch preserves the request and spends no fuel. In the example, one captured prefix of 101 and two different replies give 111 and 121. The guest instruction `add_bytes` reports `Overflow` if the sum exceeds 255. Discard that branch. The trial remains usable.

### Compute a reply inside the guest

A request may name an earlier closure in its `computation` slot. The closure takes a bit and returns the site's declared reply type. The caller can still supply the reply directly. With `dialog.replyWith(request, input, &fuel)`, one unit of fuel enters the offered closure. Zero fuel or insufficient frame or slot space leaves the request open. After entry the caller cannot reply a second time. The guest can pause inside the computation, and its return value fills the original reply slot.

For a captured request, `trial.forkWith(allocator, input, successor, capacity)` first copies the branch, then starts the computation under the chosen handler. Pass `null` to keep the saved handler. If entry runs out of space during a pump, discard that branch and try another. The [computed reply example](test/cases/context_computed.zig) checks the receiving clause and captures again inside it. This supports guest-provided closures and inert requests. These capture and fork operations do not transfer cleanup duties.

For a `.performer` request, the injected computation and the suspended body share the selected receiver. The clause that requested the computation keeps its enclosing receiver. An offered computation must work in both environments. If it performs an operation, its declared operation result must match the enclosing clause’s output as well as the ambient operation result. A shallow reply inside the computation can remove the selected handler. A later attempt by the old clause to choose a successor for that removed handler returns `NoSuccessor`.

### Cancel a guest and settle its resources

`run.context.Protected.start` starts a private Boolean dialog and acquires an ordered list of cleanup duties in one allocation. Each duty names a checked block and a byte resource. Keep the program alive until `deinit()`. Keep names and duties stable throughout `start`, including allocator callbacks. You can release those two arrays when it returns. Use a single owner without reentry. Drive it with `pump` and `respond`. Record observations and slices from `status()` borrow the run until the next operation.

A return, guest failure, `cancel(reason)` or `dispose()` closes ordinary replies. The interpreter then runs each duty from last to first. The cleanup block captures the resource byte and receives a record of two bytes describing the current primary exit.

| Left byte | Exit | Right byte |
| --- | --- | --- |
| 0 | Return | Result bit |
| 1 | Guest failure, including in a reply computation | 1 for a failed assertion or 2 for byte overflow |
| 2 | Cancellation | Reason |
| 3 | Disposal | 0 |
| 4 | Cleanup failure | Resource byte |

A cleanup succeeds by returning true. False, a failed assertion or byte overflow records the resource as failed. The first cleanup failure replaces a normal result. Further failures and all failures during exceptional exits appear in order in `status().secondary`. Inspect `root` for the original exit, `primary` for the current outcome and `remaining` for duties still owed.

During unwinding, `cancel` records the reason and number of remaining duties, even between calls to cleanup blocks. A waiting cleanup keeps its place and gets a fresh request binding. A full log returns `LogFull` without changing the wait. After settlement, `cancel` returns `Settled`.

Use `respond` for a fresh reply. To reuse an answer you already obtained, save the operation from `pendingCleanup()` with the answer when you acquire it. Call `respondAcquired` with that pair and the current binding. It checks both identities even when the name and payload repeat. See the [downstream example](test/consumer/main.zig). A renewed binding says nothing about external delivery.

This linear profile excludes nested requests. The body can use loops, calls and local handlers. Cleanup blocks are straight-line code over bits, bytes, records, observations, assertions and one-shot bit or byte requests. Admission reserves their workspace and request identities up front. If the body runs out of space, call `dispose()` and keep pumping. Supply fuel and answer pending requests until `.settled`, then call `deinit()`.

## Write a consumer

The public Zig modules are `praxis` and `praxis_data`. The [downstream test](test/consumer/main.zig) includes both binding orders and malformed records.

```zig
const l = @import("praxis").language;
const source = try l.Residual.enter(l.Term.xor(), 10);
const half = try source.bind(.first, .{ .values = .{ 0, 1 } });
var buf: [l.record_size]u8 = undefined;
const restored = try l.Residual.restore(try half.freeze(&buf));
const waiting = try restored.bind(.second, .{ .values = .{ 1, 0 } });
const done = try waiting.respond(1);
const bit = (try done.status()).returned;
```

The Boolean term has two fixed lexical slots and a reply. Repeated uses of a slot share its vector. Its checked postfix body has up to 64 operations. The direct driver works without finite state enumeration. `PXB1` snapshots carry the term and its inert partial assignment. Replaying a snapshot cannot authorize a live effect.

## What checks the compiler

- `test-kernel` checks typed completion, evidence transport and both hole orders. `law.derive` evaluates all joint assignments symbolically before seeing either implementation. The emitter factors demands through four singleton questions, explores reachable histories and refines by observations, outputs and successors. The simulation checker reconstructs required observations and edges from scalar source evaluation. It checks preservation. The refinement procedure and independent separating tests address minimality.
- `test-protocol` compares a conventional history dispatcher and the detached table runner against direct evaluation. It follows all 10,752 protocol edges from the 64 possible entries. Across the four original profiles and two changed promises, it replays a distinguishing observation for each of 10,779 pairs of reachable rows. An extra row with an identical future passes simulation and fails the distinction check. With only one reply visible, two different promises each need 39 classes. The unchanged conventional dispatcher disagrees on 128 edges per promise. The generated plans agree on every edge with their respective oracles and reject each other’s identity. An isolated owner exercises 512 races per receipt policy, running each race separately for both possible replies. It checks activation and receipt replay across local transfers, including refusal of the previous handle.
- `test-amendments` runs three programs separately for one to four replies. The compiler emits a runtime image and a trusted entry directory, then exits. A consumer linked only to the loader, data and runner executes every entry and edit. A conventional dispatcher retains the whole mask and checks each transition independently. A separate Zig verifier enumerates the policies directly. It compares all 1,020 entries and 7,512 transitions per executable across inspection, removal and full editing. With three replies, masks 0 and 5 share a removal class. Adding atom 4 separates them.
- `test-questions` checks whether three old answers determine two new ones. Of 32,768 question pairs, 8,291 admit a decoder on all histories and 20,891 admit one when two atoms always occur together. The consumer runs each exact decoder after the issuer exits. For each impossible pair, two histories agree on the old answers and disagree on a requested answer. The test also withdraws every subset of the original answers from 3,196 direct and staged routes. In 204 cases the routes need different support even though their answers agree when fully supplied.
- `test-amendments` also issues the two menus for each of 256 goals. The two entries can share a row for 58 goals. In `test-protocol`, the old constant choices leave 21 pairs of histories ambiguous. A current owner can supply the missing answers. Transfer or a permission edit invalidates the earlier lookup.
- `test-boundary` checks complete and restricted demand domains, separating examples and the difference between removals and prospective additions.
- `test-strategy` checks private decisions under partial information, timing of disclosure, finite observation costs and exhausted searches. The caller supplies each actor's visible history.
- `test-lineage` compares the emitted runtime, a literal oracle and a separately written whole-history control. It changes the observation promise, exercises all 10,752 baseline edges and runs 512 proposal races against the local owner. A matching table size alone cannot identify a plan.
- `test-stream` checks a generator with two calls, one to the consumer through a symbol map and one to the previous closure. Call order is part of the source. The late consumer may change interpretation once. Finite profiles yield 21, 43, 87, 175 and 351 classes. When optimization runs out of work, `Stream.lower` can continue with the original pending calls. The table and window attempts share a budget of transition coordinates. Unbounded switching delay and visible work retain the sequence. Session checkpoints suspend a single process-local owner.

## A scoped call after suspension

`language.Scope` describes one suspended operation. Its three bit functions belong to the saved installation, its replacement and an outer installation, in that order. The body calls either the scoped binding or the explicit outer binding. `compiler.compileScope` returns a runtime image in the supplied buffer and a matching entry. Admit it with `check.admit` and pass the entry to `run.enter`.

The first action keeps or replaces the scoped installation. The next action performs the call on zero or one. `Scope.Action` gives the action codes. A refusal returns 0 without changing the cut. Acceptance returns 1, then the operation returns `2 + bit` plus twice the receiver index when the contract exposes the receiver. The operation can run once per history. These are inert cuts.

For two identical inner functions, observing only the answer permits three states. Observing the recipient forces four. Explicit outer calls still need only three. The [scope test](test/cases/scoped.zig) exercises all 256 source and observation combinations against independent histories and the handwritten control.

`zig build test-scope` runs the same family after the issuer exits. A literal oracle compares all seven accepted histories and every refusal against the conventional dispatcher and the detached runtime. The 256 images use 880 rows and 59,040 runtime bytes in total. Each directory adds 65 bytes for the plan identity and entry. The runner freezes and restores each row before use. A dispatcher that always hides the receiver disagrees on 384 outputs.

## Resource limits and reuse

`compiler.compile` uses one logical work budget for source binding, port derivation, emission, refinement and the final simulation. It charges instruction visits, finite table coordinates, states, transitions and refinement work. The checker evaluates the 32 input triples directly and reuses those scalar answers across permission masks. Cancellation and exhaustion discard the candidate. The original term can still run. These counts describe logical operations, independent of elapsed time.

Emission writes directly into open, armed and terminal row ranges in discovery order. The refinement frontier needs three u32 arrays over the reachable states. Separate limits cover states, edges, proof storage and separator pairs. The frontier and proof limits count peak live allocation requests in those categories, including overlapping buffers. They exclude allocator bookkeeping, stack space and the emitted machine. Each refinement round computes its class map directly in the memory it will keep. The two indexing arrays live only during that calculation. The first eight round descriptors fit on the stack. For a shorter proof the result stores exactly the descriptors used. At eight rounds the compiler reserves space for the remaining possible splits within the proof budget. This can reserve unused descriptors for a deep proof. The descriptor alignment matches the class maps so a contiguous sequence of allocations can be released in reverse order.

Separator search compares output and successor observations in breadth-first action order. When the pair and frontier limits leave room to index all but one state, it queues a pair only if it joins two previously disconnected groups. Any suffix that distinguishes an omitted pair must distinguish an earlier link in the connecting chain. The first distinguishing word therefore stays shortest, with ties broken by action order. The queue keeps actual states for replay and grows in separate blocks. With a smaller index the search records individual pairs instead, so a small reachable region can still fit. Both searches report exhaustion if a limit runs out.

Evidence rows are ordered by candidate and occurrence. Evaluation and restoration match each requested use against this order, check its full identity and mark its position once. Only evaluation writes a whole assignment. Reindexing starts at the first row for each source. Duplicate detection for unordered substitution targets can still take quadratic time. Evidence and snapshots are fixed-size values, so callers must allow stack space for their chosen dimensions.

Restricted tables and menus use successive input bits to locate a row in at most 65 visits. Menus keep the first discovery order. A restricted table first maps each observed input to its earliest history. A conflicting output returns that history and the current one. At completion the table replaces each representative with its target answer and sorts by input for binary search.

For large inventories use `R.deriveInto(source, target, inventory, &table, &scratch)` with `R = factor.Restricted(n)`, `R.Table` and `R.Scratch`. The exact result borrows the table until its next use as an output. Other outcomes leave it empty. For `M = factor.Menus(n)` use `menus.compileInto(&histories, policies, &scratch)` with an `M` and `M.Scratch`. Errors preserve the previous result. Keep writable storage disjoint from inputs and from each other. Both operations take eight scratch bytes per slot and retain none. The value forms `derive` and `compile` also need room on the stack for their local scratch, values and copies.

`Problem.start` charges one tuple and one work unit per supplied world before deduplication. Each `advance` call gets a fresh budget for the remaining search over distinct worlds.

`Game` checks that each actor has at most one move per private history. With a nonempty node list, enumeration, inspection and projection reject a short binding or node buffer before validating the game. The checker scans ordered views once. For unordered views it sorts batches of keys and checks each batch against the remaining moves. Enumeration, inspection and projection use the caller’s binding scratch, so the number of batches stays bounded as the game grows. Treat that scratch as temporary across calls, including failures. The standalone `domain()` uses a fixed buffer and can still take quadratic time on large unordered inputs. Program numbers always follow declaration order.

`Observation.plans` keeps the smallest numeric masks of all minimal affordable probe sets within `max_sets`, then sorts them by cost and mask. `Plans.checked` counts the covered prefix, stopping before the first omitted minimum. `Plans.visited` counts solver calls.

The planner checks the empty set first. If any active world has no legal action, no probe policy can succeed. It discards probes that cost more than the budget or have an answer that leaves every world possible. A probe that resolves every answer on its own is a minimum by itself. Every probe needed by a larger minimum must share a path with a second probe. The planner keeps only probes that can form a pair within both the mask prefix and the price ceiling. If none can, it leaves the subset table untouched. Otherwise it checks the remaining probes together before splitting the search. If even this set cannot meet the budget, no subset can. Otherwise the planner computes the cheapest way to finish from each group of worlds and the least already spent to reach it. This rules out probes that no affordable policy can use.

When searching combinations of probes, the planner can omit a world if a retained world has the same menu and accompanies it in every maximal unresolved answer of every available probe. The planner computes these relationships for all worlds together before dropping any. Once it finds a maximal answer, it sets aside all subsets of that answer and groups the remaining answers by the first world outside it. Each later intersection that still needs a decision preserves that relationship. Answers that already permit a decision need no further probes. A matching menu alone is insufficient. Policy lookup and the caller’s scratch requirements still use the original worlds.

The planner intersects each answer with the worlds still possible at that decision. If one answer contains another, any policy for the larger set also works on the smaller one at no extra cost. Only the largest sets under inclusion carry the path’s price forward and contribute requirements on the way back. Otherwise a redundant answer can make a later decision look cheaper to reach. The containment check scans the probe’s answers once per distinct unresolved intersection.

For each possible first probe, the planner combines the requirements of its remaining answers. A probe required by one answer and ruled out by another makes that choice impossible. Across the remaining choices, only shared requirements and exclusions carry back to the caller. This keeps the search from repeating a known minimum even when several probes can play the same role.

The planner compares probes at every reachable decision where the original probe can be used within budget. A replacement must be available there, cost no more and have each unresolved answer contained in an answer of the original. A minimum never needs both. When equal-price probes can replace each other, the planner searches with the lowest ID of each group. It then expands each group one ID at a time, merging the new masks from the end of the output buffer. Every replacement increases the mask, so an omitted answer can never produce a smaller one. Callers still get each distinct choice.

The planner rules out probe pairs that cannot occur together. A probe can have later choices on the same path, and different answers can require different continuations. For each maximal answer that still needs a decision, the planner checks whether every feasible first choice for a sibling settles this answer immediately. Both answers have the same remaining budget, so that sibling’s first probe suffices without adding a probe to the plan. Coverage is transitive. Mutually covering answers have identical first choices and all of them finish immediately. Only then does the planner use the lower world mask to break a tie. Each check considers a distinct sibling once, even when many answers project to it. The planner compares masks of feasible first choices and immediate solutions. It checks the resulting menus because another decision can be free. Pricing still considers every answer.

No distinct maximal answer contains another. Pricing a first choice reads only proper subsets, so the planner temporarily stores the feasible choices in the slot for that answer’s best price. It restores the price from those choices before following the answer. An optimal choice must be present because the split itself is affordable.

For each split the planner uses the budget left after paying for it. Reaching a child more cheaply elsewhere cannot pay for its continuations here. A probe that cannot split the child cannot split any subset of it. A probe that can split it but costs too much to finish immediately may still fit later. When that distinction matters, the planner follows affordable decisions from the child, including free probes. It reuses the scratch space that held arrival costs for smaller sets of worlds whose splits it has already processed. This can revisit subsets across different splits. The resulting pairs are candidates for the search. They need not occur together in a minimum.

A feasibility check may use all the probes that occur in a prefix, even when their union lies outside it. The planner splits such a group on its highest undecided bit, so only one branch can still cross the limit. It reports only masks inside the prefix and makes at most `max_sets` solver calls.

Inside the prefix the planner chooses among the undecided probes of a known minimum if the group still contains one. Otherwise it considers all undecided probes. It prefers the probe that rules out the most other undecided probes in this branch. It first explores sets without the probe and then sets with it. This separates choices that could repeat an old answer before branching on unrelated probes. It may find a larger mask first, so it keeps the smallest masks seen and tracks the smallest one displaced when the output fills.

The planner skips ranges of earlier results whose shared bits rule out a match. When exclusions shrink the available set, it recalculates the price. A cheaper policy that needs extra probes cannot lower the reported price of a smaller set. The search can still take exponential time, including when overlapping answers allow many combinations of continuations that lead to the same minima.

`Observation.plans` and `Observation.policy` need one scratch entry per subset of active worlds. Two active worlds need four entries even if their IDs are 0 and 63. After reducing worlds, `plans` resets only the scratch entries its search workspace overlaps. The caller still supplies the full buffer and its allocator may initialize all of it. Use `policy.lookup(mask)` with the original world IDs while its scratch space remains live and unchanged. `Observation.derive` retains its direct mask-indexed output for callers supplying space through the largest mask.

Start a finite stream with `Table.initial()`. Each `push` returns a summary that carries its table’s identity through the next push or answer. Independently deriving the same table preserves that identity. A different switch limit, call order or handler family requires a new summary. Treat the table as read-only until deinitialization.

A `Window` uses a newest-first table with a zero switch limit. It can change its switch limit while it still holds the entire input, provided the new limit covers the stored symbols and fits the buffer. Once any older input has been summarized, use `extend(symbol)` to gain one switch position with one new symbol. Simply raising `cap` then fails with `IncompatibleSummary`, even when the older input happens to act like the empty word.

For a terminal answer with a finite switch limit `k`, the first `k` calls in invocation order can use either handler. All later calls use the second. A newest-first window keeps the latest `k` symbols and folds evicted symbols into a summary. An oldest-first session keeps the first `k` symbols and folds subsequent symbols in arrival order. Only the newest-first order supports increasing the limit with a new symbol once folding has started. Keep the window’s internal storage intact when copying it.

Before copying handlers for a finite stream, the optimizer checks that at least one representation can fit a row within the specified limits. It caps each row, row array and window at one quarter of the address space to leave room for scratch storage and growth. Its class index also respects the hash table’s load and capacity limits. With a positive oldest-first limit, only the window is available. When no finite representation fits those limits, `Stream.compile` reports `DerivationLimit` and `Stream.lower` can retain the pending calls under the original switch bound. Allocation failure still propagates.

Scoped compilation uses a local 512-byte scratch buffer with the caller’s allocator as fallback. No scratch survives that call. Stream sessions include alignment padding in the handler allocation when the allocator permits in-place growth. Persistent sessions release nodes in reverse allocation order.

With Zig 0.17.1’s single-threaded `FixedBufferAllocator.allocator()`, emission, refinement, separator search and stream table construction temporarily reserve the unused part of the buffer. Raw machines and search blocks grow from the high end. Results grow from the low end. The frontier and proof limits apply to allocations inside this workspace. A failed attempt releases the reservation. Success returns the unused tail and keeps one allocation for the result, which can include intermediate table storage for streams. Release results in reverse order to recover the original capacity. Interleaving other live allocations can prevent recovery. Wrappers use their own allocation and release behavior. The standard thread-safe interface also reserves the whole tail for [periodic proposals, periodic machines, return maps and choices](#compile-a-periodic-observation-of-one-natural).

Use each stream session from one caller at a time. All stream types in the module share one nonwrapping checkpoint counter. A checkpoint resumes only the session that issued it, once. Presenting another session’s checkpoint leaves the original reply cursor and ticket intact. During a persistent push, an allocator callback cannot seal, park or push the session. A failed allocation leaves it open with the prior history intact. Deinitialize only after all calls and callbacks have returned.

## Compare the finite profile

[Assumptions](test/reference/assumptions.v1.json) identify each observer and the independent checks. The [comparison inventory](test/reference/comparison.v1.json) names each caller, required observation, pinned reference fixture, command, current Praxis behavior and gap. All comparisons start open. An observed reference behavior needs an independent Praxis case before the comparison can close. Record the first diverging step, including what each participant could know, which options remained, the disposition of outstanding work and the cost already paid.

Run `zig build test` for all local controls. The build checks the files in `test/cases` against its suite registry. Each control in the assumptions file names its fixture directly. The measurement manifest identifies the generator by the exact build command at the recorded commit.

Use dedicated directories for Zig’s local cache, global cache and installed binaries. The format and source checks exclude these active outputs even inside a source tree. Keep source files out of those directories. If you switch to another custom cache, move the previous one outside the source tree first.

From the repository root, run `zig build tools` followed by `zig-out/bin/praxis-reference` to check the inventory alone. To verify the exact commits and fixture paths, supply four clean checkouts in this order.

```sh
zig-out/bin/praxis-reference "$HOROS" "$KOSMOS" "$PROTEAN_ORIGINAL" "$PROTEAN_UPDATED"
```

Use stable, unfiltered checkouts for both the reference check and the benchmark. The tools require the checkout root, compare tracked files and executable bits to the commit, and reject staged or untracked changes. They disable Git transports during verification. A missing commit or tree must be available locally before you run the check. Git diagnostics abort verification because an unreadable directory can otherwise appear clean. The scan matches paths and ignore patterns case-sensitively on every volume. A file that Git can open as `.gitignore` must have that exact spelling. Ignored build outputs are allowed. Leave the source unchanged during the run. Run `zig build test-tools` to exercise these checks in a temporary repository.

Git resolves the caller’s standard ignores, including command overrides, when listing untracked and ignored files. Those overrides cannot select a different worktree or change the commit, index and file checks. Git still decides whether a shared checkout is trusted. The verifier keeps protected `safe.directory` settings separate from caller ignores and content filters. Private auditor fixtures use their own configuration. The final audit applies the caller’s classification rules to local objects.

Each Git index, tree or ignored-path listing can occupy up to 16 MiB. The verifier drains staged-change and untracked-file lists without storing them. Across the directories it opens in one checkout, it examines at most 524,288 entries and retains up to 16 MiB of name bytes. Empty subdirectories count toward these limits. The import check accepts Zig files up to 16 MiB. Each reference manifest must be smaller than 1 MiB and the compiler pin smaller than 128 bytes.

Verification requires both a successful Git exit and complete output. Once it observes exit, the verifier gives any remaining writers two seconds to close the pipes. It records up to 4 MiB of diagnostics per command. For a longer diagnostic it reports truncation and keeps the final 320 bytes. The measurement launcher accepts reports up to 16 MiB.

Run each listed reference command separately from the corresponding project root. Use the pins in the inventory even if a pull request advances. Keep upstream tools and builds outside the Praxis build graph.

### Prepare Kosmos for offline comparisons

Export `KOSMOS_PACKAGES` and `ZIG_GLOBAL_CACHE_DIR` as separate, initially empty absolute directories outside the checkouts. Keep both for all runs. Use the inventory's Horos checkout for `HOROS` and two additional clean source directories for the historical evaluator.

| Directory | Repository and commit | Expected Zig package ID in Kosmos |
| --- | --- | --- |
| `HISTORICAL_KOSMOS` | Kosmos `62279bce8e916e7fe613fe4575b3bc12e530596f` | `baseline_hash` in `build.zig` |
| `HISTORICAL_HOROS` | Horos `d79310bb9a75f6693828ca2a4af0b6bacac8475a` | `horos_historical.hash` in `build.zig.zon` |

From the pinned Kosmos root, use absolute source paths and Zig 0.17.1. Check each printed package ID against the corresponding row.

```sh
zig build prefetch-recovery -Dhoros-source="$HOROS" -p "$KOSMOS_PACKAGES"
zig fetch "$HISTORICAL_KOSMOS"
zig fetch "$HISTORICAL_HOROS"
```

`prefetch-recovery` installs the current Horos package. The two fetches populate `$ZIG_GLOBAL_CACHE_DIR/p` from local sources. Even with `--system "$KOSMOS_PACKAGES"`, Kosmos looks there for both historical archives when running `check-semantic-driver`, `check-semantics` and `check-ordinary-specialization`. A missing archive triggers a network fetch.

### Prepare Protean

For each Protean checkout use its documented native setup with the matching archives and SQLite. Its package inventory includes permissions. Use a fresh package directory with the normal 022 creation mask. For the runtime retention comparison, set `PROTEAN_PREVIOUS_RUNTIME` to the absolute path of a different, compatible prior executable.

### Capture a benchmark sample

The reference checker, measurement tool and TigerStyle auditor each own their process handling. They share the Git checkout checks. A change confined to the auditor or reference runner leaves the installed measurement tool usable. A change to the measurement runner or its checkout checks requires rebuilding it.

The tools select Git and Zig from the caller’s `PATH` before changing directories. A relative entry can select a tool even when its absolute directory contains a colon. Such a directory cannot be passed on through `PATH` to other programs. On Linux, `logical_cpus` counts online CPUs reported by the kernel. Record any narrower process affinity in `PRAXIS_RESOURCE_LIMITS`.

From a clean Git checkout run `zig build tools`, then `zig-out/bin/praxis-measure`. The verifier compares its compiled sources with the verified snapshot before launching Zig. Rebuild the tools after switching revisions. Set `PRAXIS_RESOURCE_LIMITS` to describe any imposed limits. The tool copies only verified tracked files to a temporary directory and builds there with a fresh Zig local cache. An ignored file cannot supply a missing import. The JSON report includes the host, build filesystem, source commit and tree, Zig version, actual runtime digests and separate phase durations. The deterministic generator has no random seed. Redirect the result outside the checkout. If the host cannot report CPU details, those fields are null and the sample cannot establish CPU comparability.

`environment.zig_lib_dir` and `environment.zig_libc` record the values of `ZIG_LIB_DIR` and `ZIG_LIBC` passed to Zig after resolving relative paths against the checkout root. An unset variable appears as `null`, an empty value as `""` and a non-UTF-8 path as an array of bytes. The version and paths do not verify the contents of the compiler or its inputs.

Relative tool paths use the repository root where you run the tool. Choose a temporary directory outside the checkout with `TMPDIR`. Each build starts with private local and global Zig caches and ignores the caller’s package directory override. This adds a cold build before the executable starts timing its phases. The benchmark runs each Git and Zig command in its own process group. If interrupted during either checkout scan or compilation, the worker stops that group before removing scratch. This assumes descendants stay in the group and the cleanup worker itself can run.

When the command exits, a helper may still be forwarding output. The worker allows two seconds for captured pipes to close. If it must close them by stopping the group, the run cannot supply a sample. On cancellation the worker sends TERM once, drains both streams for up to two seconds and keeps the last 320 bytes of Git diagnostics. Repeated interrupts do not renew that interval. Suspending the foreground job with Ctrl-Z can leave its separate command running. To interrupt a run, use Ctrl-C.

If scratch removal fails, the worker reports the path and cleanup error along with any sample failure. On interruption it attempts one short diagnostic, omitting the path if it would crowd out the errors. The launcher checks for cancellation after the worker has removed scratch and exited successfully. Only then does it write the report. Delivery can block or fail after writing some bytes. Use a sample only if the command exits successfully.

After timing, the verifier scans the original word once per classifier. It checks the family dimensions, first answer and total accepted across the round-robin trials. Two wrong answers can cancel in that total. The independent context tests compare individual selectors.

The [measurement manifest](test/reference/measurement.v1.json) separates this single diagnostic run from paired performance comparisons and the future task scale sweep. To compare two implementations, retain raw samples, failures, peak working sets and the cold and warm phases separately.

## Trust and scope

`Product.identity` checks the source simulation before issuing the expected identity. `check.admit` validates a finite PRAX runtime against a trusted identity and owns its decoded copy. The header, states, edges and alignment padding share one contiguous allocation. The demo transports both through a trusted local fixture. For external input the expected identity must come from an independent trusted source. The [catalog](src/data/catalog.zig) and [wire fixtures](test/cases/wire.zig) describe the two finite projections. They are experimental and carry no general service or migration guarantees.

To start one computation, pass the result of `Product.entry(x, allowed)` to `run.enter` or `host.start`. For repeated selections, `Product.encoder()` checks the simulation once and copies the entry map and plan identity. Call `encoder.entry(x, allowed)` even after destroying the compiler product. A fresh admission of the same runtime accepts those entries. A different plan rejects them before starting a session. Entries are trusted producer data, just like the expected identity.

Keep inputs stable during each call. Keep admitted plans alive while sessions borrow them. `host.start` starts a fresh local subject with a verified entry. Only the current handle can submit or transfer it. Pass the handle by value. Transfer checks the current checkpoint, advances the generation and invalidates prior handles without allocating. Handles assume cooperative in-process callers and must never be reconstructed from integers. Close sessions after all callers stop. Process restart in the demo recovers an inert computation. Durable ownership, general higher-order control, interpreter replacement and the integrated application remain outside this first implementation.
