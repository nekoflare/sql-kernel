# sql-os

A SQL front end for the SQL-OS project: SQL programs over built-in hardware
tables (I/O ports, byte-addressed memory) are **validated and compiled ahead
of time to C++**. There is no interpreter, no VM, no SQL engine at runtime —
a program either compiles to machine code with `g++`, or it is rejected at
build time with a positioned error.

```text
SQL text ──parse──▶ AST ──validate──▶ checked program ──codegen──▶ out.cpp ──g++──▶ binary
              ▲                          │                             │
         sql-parser                 errors stop                   errors stop
        (sibling project)           here, exit 1                  here, exit 1
```

* **Parse** — the hand-written parser from the sibling `../sql-parser`
  project, reused as a library; covers essentially all of everyday SQL.
* **Validate** — catalog/arity checks, type checks, DDL/DML semantics, and
  the hardware contracts of the built-in tables (below). Every issue is
  reported as `error: line L:C: message`.
* **Generate** — a single self-contained C++ translation unit including one
  freestanding runtime header. Constructs the code generator does not handle
  yet are reported as `not yet compiled: ...` and **no file is written**;
  the CLI never emits a partial translation unit.

## Example

```sql
WITH RECURSIVE walk(n) AS (
  SELECT 1
  UNION ALL
  SELECT n + 1 FROM walk WHERE n < 5
)
SELECT n, n * n FROM walk;
```

```sh
./build/sqlos --emit walk.cpp walk.sql
g++ -std=c++17 -DSQLOS_HOSTED -I include walk.cpp tests/codegen_driver.cpp -o walk
./walk
# 1|1
# 2|4
# 3|9
# 4|16
# 5|25
```

The recursive CTE compiles to a static worklist plus a drain loop — the
anchor appends rows, then the term runs until the worklist stops growing:

```cpp
// emitted (trimmed)
static void s0(sqlos::Sink sink) {
  {                                        // anchor + term share the sink
    sqlos::Sink app0_;
    app0_.fn = [](void* c_, const sqlos::Row* r_) { /* append to w0_walk */ };
    app0_.ctx = nullptr;
    {                                      // anchor: SELECT 1
      sqlos::Row row_;
      row_.count = 1;
      row_.cells[0] = sqlos::Value::i(1LL);
      app0_.fn(app0_.ctx, &row_);
    }
    {                                      // term: SELECT n + 1 FROM walk ...
      sqlos::u32 head1_ = 0;
      while (head1_ < st_w0_walk.count) {  //   drain the growing worklist
        sqlos::u32 cur2_ = head1_;
        ++head1_;
        if (sqlos::truth(sqlos::v_lt(st_w0_walk.c0[cur2_], sqlos::Value::i(5LL)))) {
          /* append n + 1 */
        }
      }
    }
  }
  /* outer query scans st_w0_walk and emits rows through `sink` */
}
```

## Build & test

The build expects `sql-parser` as a sibling directory (wired up in
`CMakeLists.txt`):

```sh
cmake -S . -B build
cmake --build build -j
ctest --test-dir build --output-on-failure
```

The test binary can also be run directly:

```sh
./build/sqlos_tests
# OK: 153 tests, 378 checks
```

## CLI

```sh
sqlos [--check] [--emit OUT.cpp] [FILE...]
```

Several files are one program, in that order; errors then say which file.

`--check` (the default without `--emit`) validates and reports:

```sh
echo "SELECT value FROM io_8_read WHERE port = 96;" | ./build/sqlos --check
# exit 0

echo "SELECT * FROM nope;" | ./build/sqlos --check
# error: line 1:1: unknown table 'nope'
# 1 error(s)                       (exit 1)
```

`--emit` validates first, then writes the translation unit:

```sh
./build/sqlos --emit out.cpp program.sql
# exit 0 → out.cpp is complete and self-contained

./build/sqlos --emit out.cpp bad.sql
# error: line 3:1: not yet compiled: DISTINCT
# 1 error(s)                       (exit 1; out.cpp is NOT created/updated)
```

Exit status: `0` valid, `1` parse/validation/codegen errors, `2` usage or
I/O errors.

## Built-in tables

User tables live in per-table static structs (up to `SQLOS_TABLE_CAP` rows
each); these tables are backed by hardware or by fixed memory images:

| table | columns | access | compile-time contract |
|---|---|---|---|
| `io_8_read` / `io_16_read` / `io_32_read` | `port INT, value INT, wait INT` | `SELECT` only | `WHERE` must constrain `port` (e.g. `WHERE port = 96`, or with extra conjuncts); constant ports range-checked `0..65535`. Optional `wait = <expr>` — a constant `0..60000`, milliseconds — is the read's budget: while the remaining conjuncts hold false the scan re-reads its port, and a budget spent yields no row (`wait` is a scan parameter, so `wait = ...` is all it accepts in `WHERE`) |
| `io_8_write` / `io_16_write` / `io_32_write` | `port INT, value INT` | `INSERT` only | constant `port` in `0..65535`, constant `value` in the width's range (`0..255` / `0..65535` / `0..4294967295`) |
| `memory` | `address INT, value INT` | `SELECT` / `INSERT` / `UPDATE` | `SELECT`/`UPDATE` need `WHERE address = <expr>` or `address BETWEEN low AND high` (no `DELETE` — use `UPDATE`); literal addresses `>= 0`, literal values `0..255` |
| `volatile_memory` | same as `memory` | same | same, separate 64 KiB image |
| `virt_memory` | same as `memory` | same | same contracts, but the bytes sit *behind the page tables*: `address` is a virtual address translated by the tables SQL built through `phys` — a non-present page or read-only write traps. The kernel's access is a bare dereference (the CPU walks the tables; no walk code exists in C++); hosted tests emulate the walk |
| `phys` | `address INT, value INT` | `SELECT` / `INSERT` / `UPDATE` | qword window onto physical RAM: `address` is an 8-aligned byte address, `value` the 64-bit little-endian word there (any `INT` — page-table entries carry flags and frame numbers). `SELECT`/`UPDATE` need `WHERE address = <expr>` (no `BETWEEN` — rows are words, a range has no stepping); literal addresses `>= 0` and multiples of 8. Kernel reaches RAM through the HHDM; hosted simulates a 2 MiB window |
| `cr3_write` | `value INT` | `INSERT` only | loads the page-table root and flushes the TLB; constant `value` `>= 0` and a multiple of 4096 (so are computed values, trapped otherwise). Hosted records the load for the tests the way port writes are recorded |
| `memory_map` | `base INT, length INT, type TEXT` | `SELECT` only | none — a full scan of the host-filled boot memory map (one row per region; `type` is `usable` / `reserved` / `acpi_reclaimable` / `acpi_nvs` / `bad` / `bootloader` / `kernel` / `framebuffer` / `reserved_mapped`) |
| `boot_info` | `hhdm_offset, kernel_phys_base, kernel_virt_base, bootloader, bootloader_version, cmdline, firmware, framebuffer_addr` (all `TEXT`), `framebuffer_width, framebuffer_height, framebuffer_bpp, module_count, boot_time, cr3` (`INT`) | `SELECT` only | none — one row filled by the host at boot. Address columns are `0x`-hex text because upper-half HHDM/kernel addresses don't fit SQL's signed integers; a missing response arrives as `NULL` (`cr3` is the page-table root the program starts from) |
| `interrupt` | `vector INT, error INT, address INT` | `SELECT` only | the interrupt being handled: one row while its triggers run, none otherwise. `address` is CR2 |
| `cpu` | `rax` … `r15`, `rip`, `cs`, `rflags`, `rsp`, `ss`, `cr3` (all `INT`) | `SELECT` / `UPDATE` | one row, the interrupted registers. What it holds when the triggers are done is what the CPU goes on with |

Additional rules, enforced by the validator (they are errors, not
refusals): `io_*_read` is `SELECT`-only, `io_*_write` and `cr3_write` are
`INSERT`-only,
`boot_info`/`memory_map` are `SELECT`-only,
`RETURNING` / `ON CONFLICT` / `INSERT OR ...` are rejected on system
tables, and `UPDATE memory ... SET address = ...` (likewise
`volatile_memory` and `virt_memory`) is rejected.

Range failures that survive validation as runtime values (e.g. a computed
port) are trapped by the generated program rather than silently wrapped:
port/address/byte-range violations, division by zero, `NOT NULL`
violations, failed casts and capacity overruns all end in `trap()`
(`ud2` on x86 — an immediate, defined failure, never memory corruption).

## What gets validated

The validator accepts essentially the full parser grammar and checks it
against the catalog: statement-by-statement DDL/DML semantics (column
arity, assignability, defaults, `NOT NULL`, `CHECK`, `PRIMARY KEY`,
views, indexes, `ALTER` variants), expression type checking, star
expansion, subqueries in expression/FROM/`IN`/`EXISTS`, joins, set
operations, aggregates/`GROUP BY`/`HAVING`, window expressions, `WITH`
(including `WITH RECURSIVE` structure: top must be `(anchor) UNION ALL
(term)`, the term must scan the CTE exactly once, the anchor must not
reference it), and the system-table contracts above.

## What gets compiled (codegen v1)

The code generator currently emits: expressions (arithmetic, comparison,
`AND`/`OR`/`NOT`, `IN`/`BETWEEN`/`LIKE`/`ILIKE`, `CASE`, `CAST`,
`COALESCE`/`NULLIF`, string/math/bitwise builtins), `SELECT`s over tables,
CTEs and inner/cross joins of them (with `WHERE`, aliases, qualified stars),
`ORDER BY`/`LIMIT`/`OFFSET`, the aggregates `count`/`sum`/`avg`/`min`/`max`
over a whole query, `INSERT`, `UPDATE` (incl. `FROM` one table), `DELETE`,
`CREATE TRIGGER ... AFTER INSERT ON interrupt`, `CREATE TABLE` (incl. `AS SELECT`), `DROP`/`ALTER`,
`CREATE VIEW`/`CREATE INDEX` (tracked in the catalog; no runtime effect),
`VALUES`, a single recursive CTE (`WITH RECURSIVE`, anchor
`UNION ALL` term) compiled to a worklist loop, and uncorrelated scalar
subqueries `(SELECT ...)` — NULL when the subquery
returns no rows, `trap()` when it returns more than one (the standard SQL
error, through the project's defined-failure channel).

* **Joins** are nested loops in `FROM` order, each condition tested at the
  outermost loop that has all it needs. One hardware table may take part: it
  is always the innermost loop, so its address can come from the other rows
  (`FROM n JOIN phys ON phys.address = 4096 + n.i * 8`).
* **`GROUP BY`** takes columns, expressions, output names and positions;
  groups come in the order of their first rows. `HAVING` and `ORDER BY` may
  use aggregates and what is grouped by. `row_number() OVER ()` numbers the
  rows of a select list; it is the only window function.
* **Joins** are loops in loops, but an inner loop whose table has to equal
  something of the outer ones walks only the rows that do, by a hash index
  built when it is first needed. `UPDATE ... FROM` has the same.
* **`ORDER BY`** collects rows in a buffer of `SQLOS_TABLE_CAP` and sorts them
  stably; more rows than that trap. NULLs sort as in PostgreSQL (last, or
  first with `DESC`).
* **A statement does not see its own changes**: subqueries are evaluated once,
  before the first row, except those that read hardware and those in a `CASE`
  branch, which run where they stand.

Everything else **validates but is refused at codegen** with a precise
message — never silently compiled wrong, never partially written. The
messages below are representative (one per line); each is an exact string
in the compiler, asserted by the tests:

```text
not yet compiled: LEFT JOIN
not yet compiled: JOIN ... USING
not yet compiled: JOIN of two hardware tables
not yet compiled: column 'id' next to an aggregate function (GROUP BY)
not yet compiled: HAVING over the output column 'a'
not yet compiled: row_number() outside a select list
not yet compiled: DISTINCT
not yet compiled: LIMIT on a recursive CTE
not yet compiled: trigger on table 'users' (only on 'interrupt')
not yet compiled: set operation UNION
not yet compiled: window function
not yet compiled: EXISTS
not yet compiled: IN (subquery)
not yet compiled: subquery in FROM
not yet compiled: multiple CTEs
not yet compiled: non-recursive CTE 'c'
not yet compiled: SELECT from view 'v'
not yet compiled: RETURNING
not yet compiled: ON CONFLICT
not yet compiled: INSERT OR REPLACE
not yet compiled: bind parameter
not yet compiled: COLLATE
not yet compiled: GLOB
not yet compiled: DEFAULT
not yet compiled: transaction control
not yet compiled: io read tables support only WHERE port = <expr>
 not yet compiled: io read tables support only WHERE wait = <expr>
not yet compiled: memory tables support only WHERE address = <expr> or address BETWEEN low AND high
not yet compiled: phys tables support only WHERE address = <expr>
not yet compiled: UPDATE on phys supports only WHERE address = <expr>
...
```

Refusals are reported at the offending statement's position
(`error: line L:C: not yet compiled: ...`) and the exit code is 1.

## A page allocator in pure SQL

Everything above composes into a working frame allocator with **zero
allocator C++**: state lives in tables that already existed, and claim/free
are ordinary SQL statements (see `../limine-e9/kernel/src/sql/program.sql`
for the boot demo, `tests/test_codegen.cpp` for the round-trip test).

* **Bitmap** — `volatile_memory`, one bit per 4 KiB frame, bit set =
  claimed. The 64 KiB image starts zeroed, so pool bytes `32..8191`
  (frames `256..65535`, 1 MiB..256 MiB of `usable` RAM) begin fully free.
* **Cursor** — a one-row `meta (id, cursor)` table: the next byte that may
  hold a clear bit. Advanced with a plain `SET cursor = cursor + 1` once
  the byte is full, rewound on free so reclaimed frames are reused.
* **Registry** — a user table `pages (frame, owner)` records who holds
  what.

A claim is three statements: insert the registry row computed from the
hinted byte's lowest clear bit (`(~value) & (value + 1)` is the mask,
converted to the 0..7 index with a `CASE`), set that bit with
`value | ((~value) & (value + 1))`, then advance the cursor if the byte
just filled. A free reverses it: clear the bit
(`value & (255 - (1 << (frame % 8)))`), rewind the cursor to the freed
byte, delete the registry row. The pool end (`address <= 8191`) is part
of the claim's `WHERE`, so an exhausted pool matches no rows instead of
handing out memory past the end. Every address comes from a scalar
subquery over the cursor, which is what the `(SELECT ...)` feature above
made possible.

## Virtual memory in pure SQL

Same rule as the allocator: the hardware-access layer is C++, every
mapping and translation decision is SQL.

* **`phys`** is a qword window onto RAM — `address` is an 8-aligned byte
  address, `value` the 64-bit word there. The kernel reaches RAM through
  the Limine HHDM (`g_hhdm`); hosted simulates a 2 MiB window. SQL writes
  page-table entries as words, like any other value.
* **`cr3_write`** activates a root: `INSERT INTO cr3_write (value) SELECT
  cr3 FROM boot_info;` reloads CR3 (kernel: the real instruction, which
  flushes the TLB; hosted: recorded for the tests, like port writes).
* **`virt_memory`** is byte access at a *virtual* address. In the kernel
  it is a bare dereference — the CPU walks the tables SQL built; no walk
  code exists in C++. Hosted has no MMU, so it emulates the 4-level walk
  (present/writable, 4 KiB pages) as a test hook, the role `inb`/`outb`
  play for ports.

The boot demo (`../limine-e9/kernel/src/sql/program.sql`) and
`run_virt_protocol` in the tests run the same protocol as ordinary
statements: read the live root from `boot_info.cr3`, claim frames from
the allocator, write a PML4 slot *guarded* by its word still being zero,
link `root[1] -> pdpt -> pd[3] -> pt[4] -> data`, activate with
`cr3_write`, then write a byte through `virt_memory` and read it back
both through the mapping and through the data frame's word. Re-pointing
the PTE and re-flushing moves the same virtual address to a new frame
while the old frame keeps its byte. Refusals keep the surface small:
`phys` has no `BETWEEN` form (its rows are words, a range has no
stepping), so `WHERE address = <expr>` is all it accepts.

## The PS/2 keyboard in pure SQL

Same rule again: `inb` and the millisecond timer are the hardware-access
layer (C++), the controller protocol is SQL. The i8042 hands scancodes out
through two ports — status `0x64` (port 100: bit0 = a byte waits in the
output buffer, bit5 = it is a mouse byte) and data `0x60` (port 96) — so
reading the keyboard is an ordinary poll over `io_8_read` whose readiness
test and budget are both written in SQL:

```sql
WITH RECURSIVE typed(n, code) AS (
  SELECT 0, (SELECT value FROM io_8_read
              WHERE port = 96 AND wait = 3000
                AND ((SELECT value FROM io_8_read WHERE port = 100)
                     & 33) = 1)
  UNION ALL
  SELECT n + 1,
         (SELECT value FROM io_8_read
           WHERE port = 96 AND wait = 1000
             AND ((SELECT value FROM io_8_read WHERE port = 100)
                  & 33) = 1)
  FROM typed
  WHERE n < 64 AND code IS NOT NULL
)
SELECT code AS keycode FROM typed WHERE code IS NOT NULL;
```

The scan splits its conjuncts by what they need: anything that reads
`value` can only be checked after the read that produces `value`, so the
status test — which reads a *different* port — is evaluated first, then the
data port is read, then the rest. That order is the protocol: gating on the
status *after* the byte was taken would certify a buffer the read has just
emptied.

`wait = ms` is what turns that into a poll: the scan keeps re-reading its
port, one attempt per millisecond of budget, until the remaining conjuncts
hold or the budget runs out. A budget spent with no byte to show for it
yields **no row** — an empty result, which is the standard SQL answer for
"there was nothing here" — and in this program the missing row is what
stops the recursive worklist. So the bounds are visible in the SQL itself:
`wait = 3000` gives the first keystroke three seconds of silence to arrive,
`wait = 1000` gives each following one, and `n < 64` caps how many it will
take. One row per keystroke, so the 1024-row worklist cap is never
approached. Without the injection the `keycode` table prints header-only
after those three seconds and the program marches on to its last statement —
this is the poll the boot demo runs verbatim
(`../limine-e9/kernel/src/sql/program.sql`).

Hosted, the controller *and* the clock are emulated in the runtime:
`SQLOS_KEYS` (comma-separated scancodes, decimal or `0x`-prefixed)
pre-queues the stream and flips `g_hosted_kb_active`, which makes port 100
report buffer-full while bytes remain and port 96 pop the next one; hosted
`sleep_ms` costs no wall clock and records the request instead, so a test
walks the same attempt budget instantly and prints it back as
`SLEEP <ms> (x<count>)`. The hook is opt-in and scoped to the two
controller ports — ordinary port tests keep the preset-value behavior of
`SQLOS_IN_VALUE`. The test contract: `run_keyboard_poll` drains a
six-scancode queue in order, `run_keyboard_empty` proves the budget
terminates with nothing queued (and spends exactly its 3000 ms),
`run_keyboard_scoped` asserts the port scoping (and `0x`-hex parsing),
`run_wait_timeout` / `run_wait_finds_key` pin the budget and the
readiness-before-read ordering, `run_read_filter_still_applies` pins that
an absent `wait` contract does not swallow the other conjuncts,
`refusals_wait` pins `wait` as a parameter rather than a filter column,
`compile_keyboard` keeps the poll warning-free under freestanding
`-Werror`, and `recursive_unrelated_subquery` pins the validation rule it
leans on — a scalar subquery in the term is fine as long as it does not
reference the CTE itself.

## Triggers and processes

`CREATE TRIGGER name AFTER INSERT ON interrupt [WHEN ...] BEGIN ...; END`
compiles to a function the kernel calls for every interrupt, exception and
`int 0x80`, in the order the triggers were created. `NEW` is the interrupt.
A `SELECT` in a body goes to the host like any other. Bodies run with
interrupts off; text they make is given back afterwards unless they stored it.

The hardware layer copies the registers into `cpu`, runs the triggers and
loads `cpu` back; it knows nothing of processes. With them being rows of a
table, a context switch is

```sql
UPDATE process SET rax = cpu.rax, ... FROM cpu
  WHERE process.pid = (SELECT pid FROM current);
UPDATE current SET pid = (SELECT pid FROM process WHERE state = 'READY'
                          ORDER BY class DESC, vruntime, pid LIMIT 1);
UPDATE cpu SET rax = p.rax, ... FROM process p
  WHERE p.pid = (SELECT pid FROM current);
```

`../limine-e9/kernel/src/sql/` has two kernels made that way (`kernel.sql` and
`switch.sql` are what they share): a process list and an interactive shell.

Text that triggers store and later overwrite is collected: once the arena is
half full, what the tables still hold is copied to a second one between two
interrupts. Tables are all the roots there are.

## The runtime

Generated code includes exactly one header,
`include/sqlos/runtime/sqlos_runtime.hpp` — no libraries, no exceptions,
no RTTI:

* **Freestanding by default.** `g++ -std=c++17 -ffreestanding -c out.cpp`
  must succeed; the tests enforce it with `-Wall -Wextra -Werror`.
* **Hosted test hooks** via `-DSQLOS_HOSTED`: `in*` returns a preset
  value, `out*` records the write, `sleep_ms` records the request it was
  asked for — so hardware programs are unit-testable on a normal machine.
  Without it, port I/O uses x86 `in`/`out` instructions and waiting uses
  the PIT's channel 2 (ports `0x43`/`0x42`, polled in segments of at most
  50 ms) — a counter that never advances stretches a wait, it cannot hang
  the boot.
* **Dynamic values everywhere.** A `sqlos::Value` (24 bytes: kind +
  payload) represents `NULL`/`INT`/`REAL`/`TEXT`/`BOOL`; SQL `NULL`
  propagates through arithmetic, and `WHERE` treats `NULL` as false.
* **Fixed capacity.** `SQLOS_TABLE_CAP` 1024 rows per table/worklist,
  `SQLOS_MEM_BYTES` 65536 bytes per memory image, `SQLOS_ARENA_BYTES`
  65536 bytes of text storage, `SQLOS_MAX_COLS` 64 columns per row,
  `SQLOS_WAIT_MAX` 60000 ms for a read's `wait` budget.
* **Results are a callback.** The program exports
  `extern "C" void sqlos_program(sqlos::SinkFn, sqlos::HeaderFn, void*)`:
  each result set first announces its column names through `header` (skip
  it with `nullptr`), then each selected row is delivered as
  `cells[0..count)` — link it against any driver you like.

## Boots on Limine (port 0xE9)

`../limine-e9/` glues this compiler to
[limine-cpp-template](https://github.com/limine-bootloader/limine-cpp-template):
Limine boots a kernel whose `kmain()` runs `sqlos_program(...)`, and the
SQL program's `INSERT INTO io_8_write (port, value) VALUES (233, ...)` rows
execute real `out` instructions to the QEMU/Bochs debug port 0xE9:

```sh
make -C ../limine-e9 -j
rm -f e9.log
( while [ ! -s e9.log ]; do :; done; \
  printf 'sendkey s 1\n'; printf 'sendkey q 1\n'; printf 'sendkey l 1\n'; \
  sleep 46 ) | \
timeout 45 qemu-system-x86_64 -M q35 -m 2G -cdrom ../limine-e9/template-x86_64.iso \
    -boot d -display none -no-reboot \
    -device isa-debugcon,chardev=e9 -chardev file,id=e9,path=e9.log \
    -monitor stdio
cat e9.log
# WELCOME TO SQL-OS VIA PORT E9   <- staged in RAM, patched by UPDATE, streamed to 0xE9
# address | value / a / ...       <- each result set prints centered, padded
# 4 | 79 ... 0 1 1 ... 55            with " | " gaps and bars that line up
# hhdm_offset|kernel_phys_base|... <- the boot table: HHDM, kernel bases, ...
# base|length|type (20 regions)    <- the Limine memory map as a table
# 256|frame-a 257|frame-b ...      <- the pure-SQL page allocator: claim,
#                                     free, reclaim (256 comes back as frame-c)
# cr3 / slot 0 / 77 / 84662395338752 <- virtual memory in SQL: extend the
#                                     live PML4 through phys, activate with
#                                     cr3_write, read/write via virt_memory
# keycode / 31 159 16 144 38 166   <- the PS/2 poll drained three injected
#                                     taps: make and break scancodes
# E                               <- final byte, no newline
```

The monitor pipe waits for the program's first debugcon byte before
queueing the key taps, so the scancodes reach the i8042 after all of
Limine's keyboard handling is past — and they stay readable for the whole
`wait` budget of the poll (three seconds for the first keystroke, one for
each following), so the injection no longer has to land in a millisecond
window. Without the injection the `keycode` table prints header-only once
those three seconds are spent; `../limine-e9/README.md` explains the
timing in detail.

The generated translation unit is compiled with the kernel's freestanding
flags except `-mno-sse`/`-mno-80387` (the value model has doubles, which the
SysV ABI returns in `xmm`); `kmain()` enables SSE in hardware before first
use. Before the program runs, `kmain()` also copies the Limine responses
into the `boot_info` / `memory_map` built-in tables, so SQL can `SELECT`
the HHDM offset, kernel bases, framebuffer, bootloader info and the whole
memory map like any other table — plus `cr3`, the page-table root the
demo extends into working mappings entirely from SQL.
See `../limine-e9/README.md` for details.

## Tests

`tests/test_codegen.cpp` exercises three layers:

1. **Refusal contract** — every `not yet compiled: ...` message is asserted
   against a program that must first *validate* (a validation miss fails
   the test) and then refuse with the exact message at the right position.
2. **Freestanding compilation** — representative programs are generated and
   compiled with `g++ -std=c++17 -ffreestanding -Wall -Wextra -Werror`.
3. **Hosted execution** — generated code is linked with
   `tests/codegen_driver.cpp`, run, and its stdout compared cell-by-cell:
   CRUD, recursion (anchor/term/`VALUES` anchors/outer `WHERE`), hardware
   I/O (8/16/32-bit ports, both memory images), expressions, `ALTER`
   chains, star forms, simultaneous `UPDATE` assignment, deletion
   compaction, CTAS and `INSERT ... SELECT`, scalar subqueries (value,
   NULL, CTE visibility, multi-row `trap()` via `CHECK_DIES`), the
   pure-SQL page allocator round trip (claim, free, reuse, exhaustion),
   and virtual memory (qword `phys` writes, `cr3_write` activation, one
   4-level mapping built from raw `phys` words and then read, written and
   read back through `virt_memory`, with unmapped/out-of-window accesses
   `trap()`-covered via `CHECK_DIES`), `run_virt_protocol` — the
   whole protocol round trip: live root from `boot_info.cr3`, allocator
   frames, guarded slot link, then the PTE re-pointed at a sixth frame
   and re-flushed — and the PS/2 keyboard poll (a queued six-scancode
   stream drained and printed in order, its `wait` budget spent exactly
   with nothing queued, readiness checked before the data read,
   controller-port scoping of the hosted hook, and `wait` refused when
   written as a column filter).

   Joins, ordering, aggregates, `UPDATE ... FROM` and triggers run here too:
   `SQLOS_INTERRUPTS=vector[:error[:address]],...` has the driver deliver
   interrupts once the program is done. `tests/shell_driver.cpp` goes further
   and runs the whole shell kernel as a program: it pretends the CPU, the
   keyboard, the framebuffer and an ATA disk, and types stdin at it.

`tests/test_validate.cpp` covers the validator (catalog, contracts, types,
recursive-CTE structure, issue positions).

## Layout

```text
sql-os/
├── CMakeLists.txt
├── include/sqlos/
│   ├── catalog.hpp          # tables, columns, types, system classes
│   ├── positions.hpp        # statement start positions
│   ├── validate.hpp         # Validation/Issue API
│   ├── codegen.hpp          # generate() → CodegenResult
│   └── runtime/sqlos_runtime.hpp   # the freestanding runtime (single header)
├── src/
│   ├── catalog.cpp
│   ├── positions.cpp
│   ├── validate.cpp         # the validator
│   ├── codegen.cpp          # the code generator
│   └── main.cpp             # CLI: sqlos [--check] [--emit OUT.cpp] [FILE...]
└── tests/
    ├── test_validate.cpp
    ├── test_codegen.cpp
    ├── codegen_driver.cpp   # hosted driver linked into execution tests
    └── shell_driver.cpp     # runs the shell kernel on this machine
```

## Status

Validator and codegen v1 are complete and tested (153 tests, 378 checks),
and the whole pipeline boots: `../limine-e9/` compiles an SQL program into
a Limine kernel that writes port 0xE9 on real (emulated) hardware — boot
tables, the pure-SQL page allocator, and virtual memory (SQL writes the
page tables, the CPU walks them) and preemptive processes included. Next
steps on the compiler side: outer joins, correlated
subqueries (`EXISTS` / `IN (SELECT ...)` still refuse), and `RETURNING` —
each one moves from `not yet compiled:` to codegen coverage behind this
same test contract.
