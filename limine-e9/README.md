# SQL-OS on Limine — SQL runs, `outb` hits port 0xE9

This is [limine-bootloader/limine-cpp-template](https://github.com/limine-bootloader/limine-cpp-template)
glued to the SQL-OS compiler (`../sql-os`): Limine boots a kernel whose entry
point runs an **SQL program compiled ahead of time to C++** — no interpreter
anywhere. The program's `io_8_write` rows execute real `out` instructions to
port `0xE9` (233), the QEMU/Bochs debug console.

## What runs

`kernel/src/sql/program.sql`:

1. stages a message byte-by-byte in RAM (`INSERT INTO memory`)
2. patches one byte in place (`UPDATE`: `'0'` → `'O'`)
3. streams every byte from RAM to the debug port
   (`INSERT INTO io_8_write (port, value) SELECT 233, value FROM memory ...`)
4. reports memory rows and a recursive CTE (`fib`) to the kernel's row sink
   — each result set's column names arrive first, then its rows
5. dumps the bootloader's data as tables: `SELECT * FROM boot_info` (HHDM
   offset, kernel bases, framebuffer, bootloader version, boot time, and
   `cr3` — the page-table root SQL will extend) and
   the full Limine memory map (`SELECT base, length, type FROM memory_map`)
6. runs a page allocator written in SQL alone: claims frames 256/257 from
   the `volatile_memory` bitmap into the `pages` registry (scan cursor in
   the one-row `meta` table), prints registry + bitmap byte, frees
   `frame-a` and claims again — frame 256 comes back as `frame-c`
7. builds virtual memory in SQL: prints `boot_info.cr3` (the live root)
   and the zero word at its slot 1, claims four more frames for
   `pdpt`/`pd`/`pt`/`data`, links `root[1] -> pdpt -> pd[3] -> pt[4] ->
   data` through guarded `phys` writes, activates the tables with
   `INSERT INTO cr3_write`, then writes `77` through a virtual address
   and reads it back through `virt_memory` and through the data frame's
   word — no page-walking code exists in C++, the CPU does it
8. polls the PS/2 keyboard in pure SQL: a `WITH RECURSIVE` worklist that
   takes one keystroke per row — the readiness test reads the controller's
   status port (100 = `0x64`: bit0 = a byte waits, bit5 = a mouse byte —
   read and discarded either way) and `wait = ms` re-reads it until the
   data port (96 = `0x60`) has a byte to pull — printing every scancode it
   drains, and stopping once a budget of silence runs out
9. writes one more byte straight to the port (`VALUES (233, 69)` → `E`)

`kernel/src/main.cpp` — `kmain()`:

* enables SSE first (see below), runs global constructors
* fills the SQL boot tables from the Limine responses (`init_boot_tables`),
  which also installs the HHDM offset the `phys` window goes through and
  reads `CR3` into `boot_info.cr3`
* calls `sqlos_program(print_row, print_header, nullptr)`
* `print_header` opens each result set (column names, then an underline of
  matching width) and closes it when the statement ends; rows are buffered
  so every column can be sized to its widest entry and centered — the `|`
  bars line up — before `print_row` prints the table to port 0xE9

## The distribution: a shell

`make run-distro` makes `sql-os.iso` and boots it: a prompt that takes SQL.
(`QEMUFLAGS="-m 2G -enable-kvm -cpu host"` makes it quick.)

```text
sql> INSERT INTO process (name) VALUES ('HARE'), ('TORTOISE')
sql> SELECT pid, name, share FROM process ORDER BY share DESC
sql> UPDATE process SET weight = 9 WHERE name = 'TORTOISE'
sql> DELETE FROM process WHERE pid = 2
```

`HELP` lists what it understands and `SELECT * FROM tables` what there is:
processes, page frames, the memory map, the shell's own grammar, and tables you
create.

Those are in memory until `CREATE DATABASE`, and from then on on the disk
(`kernel/src/sql/disk.sql`), which `run-distro` keeps in `sql-os.img`. The
format is a log: each statement that changed a table is one sector, and
starting is saying them all again. `CREATE DATABASE` only takes a disk whose
first 256 sectors are blank, and nothing else ever writes to one that has no
database. The disk is the first of the first ATA controller, by its legacy
ports, hence the old machine (`-M pc`) that `run-distro` asks QEMU for; AHCI
and NVMe it doesn't know. The log is only shortened by dropping the last table and program, so
one that changes something ten times a second fills those 16 MB in an hour;
what comes after that is in memory only, and the shell says so.

The shell (`kernel/src/sql/shell.sql`) is SQL as well, all of it: a recursive
CTE makes tokens of the line, the grammar is a table, and an expression is
evaluated for all rows at once on a stack that is a table. A trigger has no
loops, so the shell is a process whose program is only "do the next step". That
makes it preemptible, and makes `DELETE FROM process` delete the shell too; you
are given another.

Programs can be written in SQL, and are processes like any other:

```text
sql> CREATE TABLE beats (n)
sql> INSERT INTO beats VALUES (0)
sql> CREATE PROGRAM beat AS UPDATE beats SET n = n + 1; SLEEP 1000; REPEAT
sql> INSERT INTO process (name) VALUES ('beat')
sql> SELECT n, state FROM beats, process WHERE name = 'BEAT'
```

`SLEEP` is in milliseconds, `REPEAT n` runs the program n times altogether, and
a mistake ends it. `SELECT * FROM script` lists them, `DROP PROGRAM` removes
one, and `CREATE DATABASE` keeps them too (programs, not processes: none is
running after a start). There is one evaluator, which the shell and the
programs take turns at, a statement each; so a statement is atomic, and what
you type goes first.

It has joins (`JOIN`, `LEFT JOIN`, `,`), `GROUP BY`, `HAVING` and `IN (a, b)`,
but no subqueries, `UNION` or `DISTINCT`. Numbers are integers, a statement is
at most 200 characters, all tables together have 4000 values at most, and so
does what a query has in hand at a time. More than that is an error message:
nothing typed should be able to stop the kernel.

## The other kernel: processes

`make SQL=processes run-bios` boots a process list instead: a
preemptive multitasking kernel. Programs run in ring 3 in an address space
each, and the timer takes the CPU from them. In the SQL, and nowhere else, are
the 8259 and 8254 setup, the scheduler (by `vruntime`, so CPU time follows
`weight`), the page tables of every process, the system calls, what happens to
a program that faults, the keyboard, and the process list on the screen with
its font.

| key | |
|---|---|
| `H` `T` | a hare or a tortoise: the same busy loop, weights 4 and 1 |
| `C` | a clock: sleeps, and writes its pid's last digit twice a second |
| `W` | a worker: computes, writes DONE, exits |
| `X` | a crasher: computes, writes through a null pointer, is deleted |
| `V` | a vandal: tries `cli`, is deleted |
| `F` | a family: forks three times, eight processes write A to H and exit |
| `B` | a fork bomb: takes every free line, and any that gets free |
| `1`..`9` | kills the process on that line |

What starts, ends and faults is logged to port 0xE9, with the process table
every five seconds. The programs are in `kernel/src/sql/user/programs.S`;
after changing them (or the font), `python3 kernel/src/sql/user/tables.py`
puts them into `kernel.sql` and `font.sql`.

Its limits: a program is at most a page, with a page of stack, and has no SSE
or x87 (touching them is a fault); one CPU, and the 8259s, not the APIC.

## How the glue fits together

```text
kernel/src/sql/program.sql          -- the SQL program (source of truth)
        |  sqlos --emit             -- validate + compile to C++ (make rule)
kernel/src/sql/program.cpp          -- generated; includes only
        |                              sqlos/runtime/sqlos_runtime.hpp
        |  c++ (freestanding flags, minus -mno-sse/-mno-80387 for this file)
kernel/bin-x86_64/kernel            -- linked with kmain, memory.cpp, cc-runtime
        |  Limine (BIOS or UEFI ISO)
template-x86_64.iso                 -- boots; SQL writes port 0xE9
```

Notes:

* **SSE:** the SQL-OS value model has IEEE doubles, and the SysV x86-64 ABI
  returns doubles in `xmm` registers — which the template's
  `-mno-sse -mno-80387` flags forbid. The generated translation unit is
  therefore the *one* file compiled with SSE allowed (target-specific flag in
  `kernel/GNUmakefile`), and `kmain()` turns SSE on in hardware (CR0/CR4)
  before anything from that unit — or any constructor — executes. All other
  template files keep the stock flags.
* **Regeneration:** `kernel/GNUmakefile` rebuilds `src/sql/program.cpp`
  whenever `program.sql` or the SQL-OS compiler sources change, and builds
  `../sql-os` with CMake if the `sqlos` binary is missing.
* **Sink vs. port writes:** the message text on 0xE9 comes from SQL itself
  (the `io_8_write` inserts); the table afterwards comes from SELECTed
  rows handed to the kernel's row sink — each result set announces its
  column names through the `HeaderFn` callback before its rows arrive.

## Build

Requires GNU make, git, curl, a C/C++ toolchain, `nasm`, `xorriso` (ISO) and
`qemu-system-x86_64` (run). The first `make` fetches the kernel dependencies
(`kernel/get-deps`) and the Limine release tarball.

```sh
make -j            # → template-x86_64.iso
```

## Run

```sh
make run-bios      # interactive BIOS boot (no OVMF download)
```

For the port-0xE9 output, boot headless with QEMU's isa-debugcon device
(it defaults to iobase 233 = 0xE9) and the HMP monitor on stdin. The
subshell waits for the program's first debugcon byte — proof that
Limine's keyboard handling is long past — then queues three key taps,
and keeps the monitor pipe open past `timeout` so the exit status stays
124:

```sh
rm -f e9.log
( while [ ! -s e9.log ]; do :; done; \
  printf 'sendkey s 1\n'; printf 'sendkey q 1\n'; printf 'sendkey l 1\n'; \
  sleep 46 ) | \
timeout 45 qemu-system-x86_64 -M q35 -m 2G -cdrom template-x86_64.iso \
    -boot d -display none -no-reboot \
    -device isa-debugcon,chardev=e9 -chardev file,id=e9,path=e9.log \
    -monitor stdio
cat e9.log
```

Expected (verified on a real boot):

```text
WELCOME TO SQL-OS VIA PORT E9
 address  |  value 
-------------------
    4     |   79   
    5     |   77   
    6     |   69   
    7     |   32   
 a  
----
 0  
 1  
 1  
 2  
 3  
 5  
 8  
 13 
 21 
 34 
 55 
    hhdm_offset      |  kernel_phys_base  |   kernel_virt_base   |  bootloader  |  bootloader_version  |  cmdline  |  firmware  |   framebuffer_addr   |  framebuffer_width  |  framebuffer_height  |  framebuffer_bpp  |  module_count  |  boot_time   |     cr3     
----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
 0xffff800000000000  |     0x7fe8c000     |  0xffffffff80000000  |    Limine    |        12.9.1        |           |  x86bios   |  0xffff8000fd000000  |        1280         |         800          |        32         |       -        |  1790945145  |  2146934784 
     base       |    length     |       type       
---------------------------------------------------
     4096       |    466944     |    bootloader    
    471040      |    180224     |      usable      
    654336      |     1024      |     reserved     
    983040      |     24576     |     reserved     
    1007616     |     4096      |  reserved_mapped 
    1011712     |     36864     |     reserved     
    1048576     |  2144882688   |      usable      
  2145931264    |     28672     |    bootloader    
  2145959936    |    397312     |      kernel      
  2146357248    |    372736     |    bootloader    
  2146729984    |     98304     |      usable      
  2146828288    |    520192     |    bootloader    
  2147348480    |     4096      |     reserved     
  2147352576    |     12288     |  reserved_mapped 
  2147364864    |    118784     |     reserved     
  2952790016    |   268435456   |     reserved     
  4244635648    |    4096000    |    framebuffer   
  4275159040    |     16384     |     reserved     
  4294705152    |    262144     |     reserved     
 1086626725888  |  12884901888  |     reserved     
 frame  |   owner  
-------------------
  256   |  frame-a 
  257   |  frame-b 
 value 
-------
   3   
 frame  |   owner  
-------------------
  257   |  frame-b 
  256   |  frame-c 
 value 
-------
   3   
    cr3     
------------
 2146934784 
 value 
-------
   0   
 value 
-------
  77   
     value      
----------------
 84662395338752 
 frame  |   owner  
-------------------
  257   |  frame-b 
  256   |  frame-c 
  258   |   pdpt   
  259   |    pd    
  260   |    pt    
  261   |   data   
 value 
-------
  63   
 keycode 
---------
   31    
   159   
   16    
   144   
   38    
   166   
E
```

The first line is the RAM message — `WELCOME` proves the `UPDATE` landed —
pushed out byte-by-byte by SQL. Every table is printed with centered,
space-padded cells so the `|` bars line up: the columns are sized to their
widest entry (header name or cell), and each result set prints when its
statement ends. `4 | 79` is the patched memory cell itself, `a` holds the
recursive `fib` CTE, then the two boot tables arrive — `boot_info` (filled
from the Limine responses: HHDM offset, kernel bases, bootloader
`Limine 12.9.1`, framebuffer, boot time, and the `cr3` root) and the full
20-entry memory map.
Then the page-allocator result sets arrive: `pages` shows frames 256 and
257 handed out, the `value` row is bitmap byte 32 (`3` = both bits set),
and after `frame-a` is freed the next claim brings frame 256 back as
`frame-c` — allocation, free and reuse with no allocator C++, plain SQL
over `volatile_memory`. Next comes the virtual-memory block: `cr3` prints
the live root SQL is about to extend, the first `value` table is slot 1's
word before the guarded write (`0`, so the guard passes), `77` comes back
through `virt_memory` — the CPU walked the four entries SQL just wrote —
and `84662395338752` is that byte seen from the frame's word
(`77 << 40`, byte 5 of the little-endian qword); the registry now lists
frames 258–261 as `pdpt`/`pd`/`pt`/`data` and bitmap byte 32 reads `63`
(all six claims set). Then the `keycode` table arrives: the poll is one
scan per keystroke, each re-reading the controller until a byte shows up —
six rows for the three taps the command injects, make and break scancodes
in queue order (`s` = 31/159, `q` = 16/144, `l` = 38/166; scan-code set 1
adds 128 on release). Two things still decide *when* to inject. Anything
pressed before the kernel runs is read back out of the controller by the
BIOS interrupt handler, and a key during Limine's countdown diverts to its
menu (which is why `limine.conf` sets `timeout: 0`), so the command waits
for the program's first debugcon byte — handoff long past, nothing consumes
keys anymore. After that, though, the injection no longer has to beat a
race: `wait = 3000` holds the first keystroke open for three seconds and
`wait = 1000` holds each following one for a second, so the taps land in
the queue whenever they are queued (the recipe's immediate injection, and
a deliberate one-second delay, both drain the same six rows). The
`n < 64` cap and the budget mean a boot *without* injection prints the
`keycode` header alone (2699 bytes instead of 2759) once three seconds of
silence are spent, and still reaches `E`. The trailing `E` is the
standalone `INSERT INTO io_8_write ... VALUES (233, 69)` at the end of
`program.sql` (no newline after it). `boot_time`, `cr3`, the kernel's
placement and the memory map's split points come from the boot itself, so
they differ between runs; with this exact QEMU command the allocator,
virtual-memory and keycode tables are stable. Bochs writes port 0xE9 to
its log natively.

## Layout

```text
limine-e9/
├── GNUmakefile           # ISO/run targets (from the template)
├── limine.conf           # Limine boot entry
└── kernel/
    ├── GNUmakefile       # + SQL-OS rules: sqlos regeneration, SSE TU flags
    ├── get-deps          # freestanding headers, cc-runtime, limine-protocol
    ├── linker-scripts/
    └── src/
        ├── main.cpp      # kmain: SSE enable, sqlos_program(), E9 row sink
        ├── interrupts.cpp   # GDT, TSS, IDT, interrupt entry
        ├── memory.cpp    # memcpy/memset/memmove/memcmp (from the template)
        └── sql/
            ├── program.sql   # the SQL program
            ├── kernel.sql    # processes, memory, system calls
            ├── font.sql
            ├── list.sql      # the process list (make SQL=processes)
            ├── shell.sql     # the shell (make SQL=shell, make distro)
            ├── disk.sql      # its tables, on an ATA disk
            ├── switch.sql    # the scheduler and the context switch
            ├── user/         # its programs and font
            └── program.cpp   # generated by `sqlos --emit` (do not edit)
```

Based on the Limine C++ template (see `LICENSE`); the framebuffer demo was
replaced with the SQL runner.
