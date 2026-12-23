-- Processes, in SQL: what every kernel here is built on.
--
-- A process is a row. The timer fires triggers; the scheduler is a SELECT, a
-- context switch is two UPDATEs, a system call is a trigger, and a program
-- that faults is a DELETE. What the programs run on is real: ring 3, an
-- address space each, taken off the CPU by the timer whether they like it or
-- not. No C++ knows that there are processes.
--
-- A kernel is this file, font.sql, what it is for (list.sql, shell.sql) and
-- switch.sql, in that order: triggers run in the order they are written.

-- ---------------------------------------------------------------- tables ---

CREATE TABLE process (
  pid INT, name TEXT, state TEXT, slot INT, class INT,
  weight INT, vruntime INT, ticks INT, recent INT, share INT, wake INT,
  rax INT, rbx INT, rcx INT, rdx INT, rsi INT, rdi INT, rbp INT,
  r8 INT, r9 INT, r10 INT, r11 INT, r12 INT, r13 INT, r14 INT, r15 INT,
  rip INT, cs INT, rflags INT, rsp INT, ss INT, cr3 INT
);
CREATE TABLE current (pid INT);          -- whose registers the CPU has
CREATE TABLE clock (tick INT, next_pid INT, next_request INT);
-- Waiting to be started: a program, or with a parent a copy of that process.
CREATE TABLE request (id INT, program TEXT, parent INT);
CREATE TABLE starting (pid INT, slot INT, program TEXT, parent INT);

-- `image` is whose code it runs.
CREATE TABLE program (name TEXT, weight INT, scancode INT, image TEXT);
CREATE TABLE code (program TEXT, i INT, word INT);
CREATE TABLE frame (address INT, pid INT, part TEXT);      -- pid NULL: free
CREATE TABLE link (parent TEXT, slot INT, child TEXT, flags INT);

CREATE TABLE n (i INT);                  -- 0..1023, to join with
CREATE TABLE glyph (ch TEXT, code INT, bits INT);
CREATE TABLE dot (i INT);
CREATE TABLE half (i INT);
CREATE TABLE screen (base INT, pitch INT, width INT, height INT);
CREATE TABLE slot (i INT, pid INT);      -- places for processes, NULL: free
CREATE TABLE written (code INT);         -- what a process has just written
CREATE TABLE scancode (value INT);       -- the key that is being handled

INSERT INTO n WITH RECURSIVE count(i) AS (
  SELECT 0 UNION ALL SELECT i + 1 FROM count WHERE i < 1023
) SELECT i FROM count;

-- A glyph's 48 pixels, and the two lines each is high.
INSERT INTO dot SELECT i FROM n WHERE i < 48;
INSERT INTO half VALUES (0), (1);

INSERT INTO clock VALUES (0, 1, 6);
INSERT INTO slot SELECT i, NULL FROM n WHERE i BETWEEN 1 AND 32;

INSERT INTO program (name, weight, scancode) VALUES
  ('HARE', 4, 35), ('TORTOISE', 1, 20), ('CLOCK', 2, 46),
  ('WORKER', 2, 17), ('CRASHER', 2, 45), ('VANDAL', 2, 47),
  ('FAMILY', 2, 33), ('BOMB', 1, 48);
UPDATE program SET image = name;

-- Memory: 256 frames from the first usable region above 1 MiB they fit in.
INSERT INTO frame
  SELECT m.base + n.i * 4096, NULL, NULL
  FROM n JOIN memory_map m ON m.base = (
    SELECT base FROM memory_map
    WHERE type = 'usable' AND base >= 1048576 AND length >= 1048576
    ORDER BY base LIMIT 1)
  WHERE n.i < 256;

-- An address space: which table has which in which entry, and how. 7 is
-- present, writable, the process's; 5 the same but read-only. The stack's
-- top bit is NX.
INSERT INTO link VALUES
  ('pml4', 0, 'pdpt', 7),
  ('pdpt', 0, 'pd', 7),
  ('pd', 2, 'pt', 7),                          -- 0x400000
  ('pt', 0, 'code', 5),                        -- 0x400000
  ('pt', 1, 'stack', -9223372036854775801);    -- 0x401000

-- Pid 0 is the kernel's idle loop, which is running now: its registers come
-- with the first interrupt. Class 0 only runs when nobody else can.
INSERT INTO process (pid, name, state, class, weight, vruntime, ticks, recent,
                     share, cr3)
  SELECT 0, 'IDLE', 'READY', 0, 1, 0, 0, 0, 0, cr3 FROM boot_info;
INSERT INTO current VALUES (0);

-- The framebuffer is memory like any other. A row of `phys` is two pixels.
INSERT INTO screen
  SELECT m.base, b.framebuffer_width * 4, b.framebuffer_width,
         b.framebuffer_height
  FROM memory_map m, boot_info b
  WHERE m.type = 'framebuffer' AND b.framebuffer_bpp = 32 LIMIT 1;

-- The programs: user/programs.S, by user/tables.py.
-- <code>
INSERT INTO code (program, i, word) VALUES
  ('HARE', 0, -3689348612358930616), ('TORTOISE', 0, -3689348612358930616),
  ('CLOCK', 0, 3567076304761127864), ('CLOCK', 1, -628252148017481262),
  ('CLOCK', 2, -2339259158927423247), ('CLOCK', 3, -4647489415562657352),
  ('CLOCK', 4, 5188320493618), ('CLOCK', 5, -3689348693967713024),
  ('WORKER', 0, 196608000047432), ('WORKER', 1, -4612963882879156224),
  ('WORKER', 2, 1889785610308), ('WORKER', 3, 342515305728),
  ('WORKER', 4, -4647489415562657352), ('WORKER', 5, 1889785610318),
  ('WORKER', 6, 299565632768), ('WORKER', 7, -4647489415562657352),
  ('WORKER', 8, 1889785610272), ('WORKER', 9, 11685383424),
  ('WORKER', 10, -3689348814741929779), ('CRASHER', 0, 5221701202743510856),
  ('CRASHER', 1, 2667475995580549631), ('CRASHER', 2, 4294967296),
  ('CRASHER', 3, -3689348814741897493), ('VANDAL', 0, -3689348814738625542),
  ('FAMILY', 0, 4111381224241), ('FAMILY', 1, -9165669666628716544),
  ('FAMILY', 2, 249317033074426184), ('FAMILY', 3, 5254141442900885320),
  ('FAMILY', 4, -9131015389046056567), ('FAMILY', 5, -3891312311387619135),
  ('FAMILY', 6, 124094186354899829), ('FAMILY', 7, 765813288075264),
  ('FAMILY', 8, -3689348816016965632), ('BOMB', 0, -1476955277893827144),
  ('BOMB', 1, -3689348814741910281), ('SHELL', 0, -1476955277893826888),
  ('SHELL', 1, -3689348814741910281), ('RUNNER', 0, -8034196335345269064),
  ('RUNNER', 1, -3689348814741899541);
-- </code>

-- -------------------------------------------------------------- hardware ---

-- The 8259s: interrupts 0..15 become vectors 32..47; only the timer and the
-- keyboard are let through.
INSERT INTO io_8_write (port, value) VALUES
  (32, 17), (160, 17), (33, 32), (161, 40), (33, 4), (161, 2),
  (33, 1), (161, 1), (33, 252), (161, 255);

-- The 8254: 1193182 / 11932 = 100 interrupts a second.
INSERT INTO io_8_write (port, value) VALUES (67, 52), (64, 156), (64, 46);

-- -------------------------------------------------------------- triggers ---
--
-- They run in the order they are written, all of them for every interrupt.

-- 1. The registers belong to whoever was running. From here on the kernel is
--    on its own page tables: the ones of a process may be about to go.
CREATE TRIGGER save AFTER INSERT ON interrupt BEGIN
  UPDATE process SET
    rax = cpu.rax, rbx = cpu.rbx, rcx = cpu.rcx, rdx = cpu.rdx,
    rsi = cpu.rsi, rdi = cpu.rdi, rbp = cpu.rbp, r8 = cpu.r8, r9 = cpu.r9,
    r10 = cpu.r10, r11 = cpu.r11, r12 = cpu.r12, r13 = cpu.r13,
    r14 = cpu.r14, r15 = cpu.r15, rip = cpu.rip, cs = cpu.cs,
    rflags = cpu.rflags, rsp = cpu.rsp, ss = cpu.ss, state = 'READY'
  FROM cpu
  WHERE process.pid = (SELECT pid FROM current);
  INSERT INTO cr3_write (value) SELECT cr3 FROM process WHERE pid = 0;
END;

-- 2. The timer: time passes, whoever ran pays for it by weight, and who has
--    slept enough wakes, no further behind than the one that waits longest.
CREATE TRIGGER tick AFTER INSERT ON interrupt WHEN NEW.vector = 32 BEGIN
  INSERT INTO io_8_write (port, value) VALUES (32, 32);
  UPDATE clock SET tick = tick + 1;
  UPDATE process SET ticks = ticks + 1, recent = recent + 1,
                     vruntime = vruntime + 1200 / weight
    WHERE pid = (SELECT pid FROM current);
  UPDATE process SET state = 'READY',
      vruntime = CASE WHEN vruntime < (SELECT min(vruntime) FROM process
                                       WHERE class = 1 AND state = 'READY')
                      THEN (SELECT min(vruntime) FROM process
                            WHERE class = 1 AND state = 'READY')
                      ELSE vruntime END
    WHERE state = 'SLEEP' AND wake <= (SELECT tick FROM clock);
  UPDATE process SET share = recent WHERE (SELECT tick FROM clock) % 100 = 0;
  UPDATE process SET recent = 0 WHERE (SELECT tick FROM clock) % 100 = 0;
END;

-- 3. System calls. The caller's registers are in its row by now, and what it
--    gets back is written there.
CREATE TRIGGER syscall AFTER INSERT ON interrupt WHEN NEW.vector = 128 BEGIN
  INSERT INTO io_8_write (port, value)
    SELECT 233, rdi & 255 FROM process
    WHERE pid = (SELECT pid FROM current) AND rax = 1;
  DELETE FROM written;
  INSERT INTO written SELECT rdi & 255 FROM process
    WHERE pid = (SELECT pid FROM current) AND rax = 1;
  UPDATE process SET state = 'EXITED'
    WHERE pid = (SELECT pid FROM current) AND rax = 2;
  UPDATE process SET state = 'SLEEP', wake = rdi + (SELECT tick FROM clock)
    WHERE pid = (SELECT pid FROM current) AND rax = 4;
  -- fork: the parent stands still until `start` has made the copy.
  INSERT INTO request
    SELECT c.next_request, p.name, p.pid FROM clock c, process p
    WHERE p.pid = (SELECT pid FROM current) AND p.rax = 5;
  UPDATE clock SET next_request = next_request + 1;
  UPDATE process SET state = 'FORKING'
    WHERE pid = (SELECT pid FROM current) AND rax = 5;
  UPDATE process SET rax = CASE rax WHEN 3 THEN pid ELSE 0 END
    WHERE pid = (SELECT pid FROM current);
END;

-- 4. Exceptions: the kernel has none, so it is the process's fault.
CREATE TRIGGER fault AFTER INSERT ON interrupt WHEN NEW.vector < 32 BEGIN
  SELECT pid, name, NEW.vector AS exception, NEW.address AS address, rip
    FROM process WHERE pid = (SELECT pid FROM current);
  UPDATE process SET state = 'CRASHED' WHERE pid = (SELECT pid FROM current);
END;
