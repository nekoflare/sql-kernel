-- Processes, in SQL. `make SQL=processes run`
--
-- A process is a row. The timer fires triggers; the scheduler is a SELECT, a
-- context switch is two UPDATEs, a system call is a trigger, and a program
-- that faults is a DELETE. What the programs run on is real: ring 3, an
-- address space each, taken off the CPU by the timer whether they like it or
-- not. No C++ knows that there are processes.
--
-- Keys: H hare, T tortoise, C clock, W worker, X crasher, V vandal, F family,
-- B bomb start one; 1..9 kill the process on that line.

-- ---------------------------------------------------------------- tables ---

CREATE TABLE process (
  pid INT, name TEXT, state TEXT, line INT, class INT,
  weight INT, vruntime INT, ticks INT, recent INT, share INT, wake INT,
  rax INT, rbx INT, rcx INT, rdx INT, rsi INT, rdi INT, rbp INT,
  r8 INT, r9 INT, r10 INT, r11 INT, r12 INT, r13 INT, r14 INT, r15 INT,
  rip INT, cs INT, rflags INT, rsp INT, ss INT, cr3 INT
);
CREATE TABLE current (pid INT);          -- whose registers the CPU has
CREATE TABLE clock (tick INT, next_pid INT, next_request INT);
-- Waiting to be started: a program, or with a parent a copy of that process.
CREATE TABLE request (id INT, program TEXT, parent INT);
CREATE TABLE starting (pid INT, line INT, program TEXT, parent INT);

CREATE TABLE program (name TEXT, weight INT, scancode INT);
CREATE TABLE code (program TEXT, i INT, word INT);
CREATE TABLE frame (address INT, pid INT, part TEXT);      -- pid NULL: free
CREATE TABLE link (parent TEXT, slot INT, child TEXT, flags INT);

CREATE TABLE n (i INT);                  -- 0..639, to join with
CREATE TABLE glyph (ch TEXT, code INT, bits INT);
CREATE TABLE decimal (place INT, unit INT);
CREATE TABLE screen (base INT, pitch INT, width INT);
CREATE TABLE line (i INT, pid INT);      -- lines of the list, pid NULL: free
CREATE TABLE color (state TEXT, rgb INT);
CREATE TABLE cursor (at INT);
CREATE TABLE scancode (value INT);       -- the key that is being handled

INSERT INTO n WITH RECURSIVE count(i) AS (
  SELECT 0 UNION ALL SELECT i + 1 FROM count WHERE i < 639
) SELECT i FROM count;

INSERT INTO clock VALUES (0, 1, 6);
INSERT INTO cursor VALUES (0);
INSERT INTO line SELECT i, NULL FROM n WHERE i BETWEEN 1 AND 9;

INSERT INTO program VALUES
  ('HARE', 4, 35), ('TORTOISE', 1, 20), ('CLOCK', 2, 46),
  ('WORKER', 2, 17), ('CRASHER', 2, 45), ('VANDAL', 2, 47),
  ('FAMILY', 2, 33), ('BOMB', 1, 48);

-- Everything is started the same way, the first ones too.
INSERT INTO request (id, program) VALUES
  (1, 'HARE'), (2, 'TORTOISE'), (3, 'CLOCK'), (4, 'WORKER'), (5, 'CRASHER');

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
  ('BOMB', 1, -3689348814741910281);
-- </code>

-- <glyph>
INSERT INTO glyph (ch, code, bits) VALUES
  (' ', 32, 0), ('A', 65, 1186778125390), ('B', 66, 1049334977615),
  ('C', 67, 980343329870), ('D', 68, 1049335501903), ('E', 69, 2131398234207),
  ('F', 70, 69813932127), ('G', 71, 2080130733134), ('H', 72, 1186778125393),
  ('I', 73, 966435815694), ('J', 74, 422116885020), ('K', 75, 1177979474513),
  ('L', 76, 2131394564161), ('M', 77, 1186775520977),
  ('N', 78, 1186909729873), ('O', 79, 980616025166), ('P', 80, 69813998671),
  ('Q', 81, 1521849013326), ('R', 82, 1177982669903),
  ('S', 83, 1048244129886), ('T', 84, 279241048351), ('U', 85, 980616025169),
  ('V', 86, 285905065041), ('W', 87, 710101242961), ('X', 88, 1186653578321),
  ('Y', 89, 279242675281), ('Z', 90, 2131412157471), ('0', 48, 980650660942),
  ('1', 49, 966435815812), ('2', 50, 2132520535118), ('3', 51, 980596834847),
  ('4', 52, 558868243208), ('5', 53, 980598976607), ('6', 54, 980615434380),
  ('7', 55, 139621073951), ('8', 56, 980615238734), ('9', 57, 421183165518),
  ('-', 45, 8126464), ('.', 46, 418759311360), (':', 58, 6543139200),
  ('/', 47, 1108378624), ('%', 37, 1676145624259), ('=', 61, 520220672),
  ('!', 33, 274946081028);
-- </glyph>

-- ---------------------------------------------------------------- screen ---

-- The framebuffer is memory like any other. A row of `phys` is two pixels, so
-- a glyph's pixel is one row wide and two lines high.
INSERT INTO screen
  SELECT m.base, b.framebuffer_width * 4, b.framebuffer_width
  FROM memory_map m, boot_info b
  WHERE m.type = 'framebuffer' AND b.framebuffer_bpp = 32 LIMIT 1;

INSERT INTO decimal VALUES (0, 10000), (1, 1000), (2, 100), (3, 10), (4, 1);
INSERT INTO color VALUES
  ('READY', 8421504), ('RUNNING', 5308240), ('SLEEP', 4235519),
  ('FORKING', 16753920);

-- Clear 320 lines, then the title.
INSERT INTO phys (address, value)
  SELECT s.base + y.i * s.pitch + x.i * 8, 0
  FROM screen s, n y, n x
  WHERE y.i < 320 AND x.i < s.width / 2;

INSERT INTO phys (address, value)
  SELECT s.base + (8 + (p.i / 6) * 2 + v.i) * s.pitch
           + (8 + c.i * 6 + p.i % 6) * 8,
         ((g.bits >> p.i) & 1) * 72057589759737855
  FROM screen s
  JOIN n c ON c.i < 40
  JOIN glyph g ON g.ch = substr('  PID NAME      STATE     TICKS  CPU', c.i + 1, 1)
  JOIN n p ON p.i < 48
  JOIN n v ON v.i < 2;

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
END;

-- 3. The keyboard asks for programs, and kills by line. It can't ask for more
--    than 32 ahead: a table that is full is a trap, and that the kernel's end.
CREATE TRIGGER keyboard AFTER INSERT ON interrupt WHEN NEW.vector = 33 BEGIN
  DELETE FROM scancode;
  INSERT INTO scancode SELECT value FROM io_8_read WHERE port = 96;
  INSERT INTO io_8_write (port, value) VALUES (32, 32);
  INSERT INTO request (id, program)
    SELECT c.next_request, p.name FROM clock c, program p
    WHERE p.scancode = (SELECT value FROM scancode)
      AND (SELECT count(*) FROM request) < 32;
  UPDATE clock SET next_request = next_request + 1;
  UPDATE process SET state = 'KILLED'
    WHERE line = (SELECT value FROM scancode) - 1;
END;

-- 4. System calls. The caller's registers are in its row by now, and what it
--    gets back is written there.
CREATE TRIGGER syscall AFTER INSERT ON interrupt WHEN NEW.vector = 128 BEGIN
  INSERT INTO io_8_write (port, value)
    SELECT 233, rdi & 255 FROM process
    WHERE pid = (SELECT pid FROM current) AND rax = 1;
  INSERT INTO phys (address, value)
    SELECT s.base + (264 + (cursor.at / 50) * 16 + (b.i / 6) * 2 + v.i) * s.pitch
             + (8 + (cursor.at % 50) * 6 + b.i % 6) * 8,
           ((g.bits >> b.i) & 1) * 72057589759737855
    FROM process p
    JOIN screen s ON p.pid = (SELECT pid FROM current) AND p.rax = 1
    JOIN cursor ON cursor.at >= 0
    JOIN glyph g ON g.code = p.rdi
    JOIN n b ON b.i < 48
    JOIN n v ON v.i < 2;
  UPDATE cursor SET at = (at + 1) % 150
    WHERE (SELECT rax FROM cpu) = 1;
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

-- 5. Exceptions: the kernel has none, so it is the process's fault.
CREATE TRIGGER fault AFTER INSERT ON interrupt WHEN NEW.vector < 32 BEGIN
  SELECT pid, name, NEW.vector AS exception, NEW.address AS address, rip
    FROM process WHERE pid = (SELECT pid FROM current);
  UPDATE process SET state = 'CRASHED' WHERE pid = (SELECT pid FROM current);
END;

-- 6. Whoever is done gives everything back.
CREATE TRIGGER reap AFTER INSERT ON interrupt
WHEN (SELECT count(*) FROM process
      WHERE state IN ('EXITED', 'KILLED', 'CRASHED')) > 0 BEGIN
  SELECT pid, name, state, ticks FROM process
    WHERE state IN ('EXITED', 'KILLED', 'CRASHED');
  INSERT INTO phys (address, value)
    SELECT s.base + (16 + p.line * 24 + y.i) * s.pitch + x.i * 8, 0
    FROM process p, screen s, n y, n x
    WHERE p.state IN ('EXITED', 'KILLED', 'CRASHED')
      AND y.i < 16 AND x.i < s.width / 2;
  UPDATE frame SET pid = NULL, part = NULL FROM process p
    WHERE frame.pid = p.pid AND p.state IN ('EXITED', 'KILLED', 'CRASHED');
  UPDATE line SET pid = NULL FROM process p
    WHERE line.pid = p.pid AND p.state IN ('EXITED', 'KILLED', 'CRASHED');
  UPDATE request SET id = NULL FROM process p
    WHERE request.parent = p.pid
      AND p.state IN ('EXITED', 'KILLED', 'CRASHED');
  DELETE FROM request WHERE id IS NULL;
  DELETE FROM process WHERE state IN ('EXITED', 'KILLED', 'CRASHED');
END;

-- 7. Starts one of those asked for, when there is a line and memory for it.
--    Until then the request waits in its table. A fork is the same, but that
--    memory and registers are the parent's and not a program's.
CREATE TRIGGER start AFTER INSERT ON interrupt
WHEN (SELECT count(*) FROM request) > 0
 AND (SELECT count(*) FROM line WHERE pid IS NULL) > 0
 AND (SELECT count(*) FROM frame WHERE pid IS NULL) >= 6 BEGIN
  DELETE FROM starting;
  INSERT INTO starting
    SELECT c.next_pid, l.i, r.program, r.parent FROM clock c, line l, request r
    WHERE l.i = (SELECT min(i) FROM line WHERE pid IS NULL)
      AND r.id = (SELECT min(id) FROM request);
  DELETE FROM request WHERE id = (SELECT min(id) FROM request);
  UPDATE clock SET next_pid = next_pid + 1;
  UPDATE line SET pid = s.pid FROM starting s WHERE line.i = s.line;

  -- Six frames.
  UPDATE frame SET pid = (SELECT pid FROM starting), part = 'pml4'
    WHERE address = (SELECT min(address) FROM frame WHERE pid IS NULL);
  UPDATE frame SET pid = (SELECT pid FROM starting), part = 'pdpt'
    WHERE address = (SELECT min(address) FROM frame WHERE pid IS NULL);
  UPDATE frame SET pid = (SELECT pid FROM starting), part = 'pd'
    WHERE address = (SELECT min(address) FROM frame WHERE pid IS NULL);
  UPDATE frame SET pid = (SELECT pid FROM starting), part = 'pt'
    WHERE address = (SELECT min(address) FROM frame WHERE pid IS NULL);
  UPDATE frame SET pid = (SELECT pid FROM starting), part = 'code'
    WHERE address = (SELECT min(address) FROM frame WHERE pid IS NULL);
  UPDATE frame SET pid = (SELECT pid FROM starting), part = 'stack'
    WHERE address = (SELECT min(address) FROM frame WHERE pid IS NULL);

  -- Whatever they had is nobody's business.
  INSERT INTO phys (address, value)
    SELECT f.address + n.i * 8, 0 FROM frame f JOIN n ON n.i < 512
    WHERE f.pid = (SELECT pid FROM starting);

  -- The kernel is in the upper half of every address space.
  INSERT INTO phys (address, value)
    SELECT f.address + n.i * 8, phys.value
    FROM frame f
    JOIN n ON n.i BETWEEN 256 AND 511
    JOIN phys ON phys.address = (SELECT cr3 FROM boot_info) + n.i * 8
    WHERE f.part = 'pml4' AND f.pid = (SELECT pid FROM starting);

  -- The page tables, all of them.
  INSERT INTO phys (address, value)
    SELECT parent.address + link.slot * 8, child.address + link.flags
    FROM link
    JOIN frame parent ON parent.part = link.parent
    JOIN frame child ON child.part = link.child AND child.pid = parent.pid
    WHERE parent.pid = (SELECT pid FROM starting);

  INSERT INTO phys (address, value)
    SELECT f.address + c.i * 8, c.word
    FROM starting s
    JOIN frame f ON f.pid = s.pid AND f.part = 'code'
    JOIN code c ON c.program = s.program
    WHERE s.parent IS NULL;
  INSERT INTO phys (address, value)
    SELECT child.address + n.i * 8, phys.value
    FROM starting s
    JOIN frame child ON child.pid = s.pid AND child.part IN ('code', 'stack')
    JOIN frame parent ON parent.pid = s.parent AND parent.part = child.part
    JOIN n ON n.i < 512
    JOIN phys ON phys.address = parent.address + n.i * 8;

  -- cs 35 and ss 27 are ring 3's, rflags 514 has interrupts on.
  INSERT INTO process
    SELECT s.pid, s.program, 'READY', s.line, 1, p.weight,
           coalesce((SELECT min(vruntime) FROM process
                     WHERE class = 1 AND state = 'READY'), 0),
           0, 0, 0, 0,
           0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
           4194304, 35, 514, 4202496, 27, f.address
    FROM starting s
    JOIN program p ON p.name = s.program
    JOIN frame f ON f.pid = s.pid AND f.part = 'pml4'
    WHERE s.parent IS NULL;

  -- fork() itself: 0 in the child's rax, the child's pid in the parent's.
  INSERT INTO process
    SELECT s.pid, p.name, 'READY', s.line, p.class, p.weight, p.vruntime,
           0, 0, 0, 0,
           0, p.rbx, p.rcx, p.rdx, p.rsi, p.rdi, p.rbp, p.r8, p.r9, p.r10,
           p.r11, p.r12, p.r13, p.r14, p.r15, p.rip, p.cs, p.rflags, p.rsp,
           p.ss, f.address
    FROM starting s
    JOIN process p ON p.pid = s.parent
    JOIN frame f ON f.pid = s.pid AND f.part = 'pml4';
  UPDATE process SET rax = s.pid, state = 'READY' FROM starting s
    WHERE process.pid = s.parent;
  SELECT pid, program AS started, parent FROM starting;
END;

-- 8. Four times a second, the list.
CREATE TRIGGER draw AFTER INSERT ON interrupt
WHEN NEW.vector = 32 AND (SELECT tick FROM clock) % 25 = 0 BEGIN
  UPDATE process SET share = recent WHERE (SELECT tick FROM clock) % 100 = 0;
  UPDATE process SET recent = 0 WHERE (SELECT tick FROM clock) % 100 = 0;
  UPDATE process SET state = 'RUNNING' WHERE pid = (SELECT pid FROM current);

  INSERT INTO phys (address, value)
    SELECT s.base + (16 + p.line * 24 + (b.i / 6) * 2 + v.i) * s.pitch
             + (8 + c.i * 6 + b.i % 6) * 8,
           ((g.bits >> b.i) & 1) * color.rgb * 4294967297
    FROM process p
    JOIN screen s ON p.class = 1
    JOIN color ON color.state = p.state
    JOIN n c ON c.i < 26
    JOIN glyph g ON g.ch = CASE
      WHEN c.i = 0 THEN substr('0123456789', p.line + 1, 1)
      WHEN c.i = 3 THEN substr('0123456789', p.pid / 10 % 10 + 1, 1)
      WHEN c.i = 4 THEN substr('0123456789', p.pid % 10 + 1, 1)
      WHEN c.i BETWEEN 6 AND 14 AND c.i - 5 <= length(p.name)
        THEN substr(p.name, c.i - 5, 1)
      WHEN c.i BETWEEN 16 AND 23 AND c.i - 15 <= length(p.state)
        THEN substr(p.state, c.i - 15, 1)
      ELSE ' ' END
    JOIN n b ON b.i < 48
    JOIN n v ON v.i < 2;

  INSERT INTO phys (address, value)
    SELECT s.base + (16 + p.line * 24 + (b.i / 6) * 2 + v.i) * s.pitch
             + (8 + (26 + d.place) * 6 + b.i % 6) * 8,
           ((g.bits >> b.i) & 1) * color.rgb * 4294967297
    FROM process p
    JOIN screen s ON p.class = 1
    JOIN color ON color.state = p.state
    JOIN decimal d ON d.place >= 0
    JOIN glyph g ON g.code = 48 + p.ticks / d.unit % 10
    JOIN n b ON b.i < 48
    JOIN n v ON v.i < 2;

  -- A bar: two pixels for each hundredth of the last second.
  INSERT INTO phys (address, value)
    SELECT s.base + (18 + p.line * 24 + y.i) * s.pitch + (206 + x.i) * 8,
           CASE WHEN x.i < p.share THEN color.rgb ELSE 2105376 END * 4294967297
    FROM process p
    JOIN screen s ON p.class = 1
    JOIN color ON color.state = p.state
    JOIN n y ON y.i < 10
    JOIN n x ON x.i < 100;
END;

-- 9. And every five seconds the same on the debug port.
CREATE TRIGGER report AFTER INSERT ON interrupt
WHEN NEW.vector = 32 AND (SELECT tick FROM clock) % 500 = 0 BEGIN
  SELECT pid, name, state, weight, ticks, share, vruntime
    FROM process ORDER BY class, pid;
END;

-- 10. The scheduler.
CREATE TRIGGER schedule AFTER INSERT ON interrupt BEGIN
  UPDATE process SET state = 'READY' WHERE state = 'RUNNING';
  UPDATE current SET pid = (
    SELECT pid FROM process WHERE state = 'READY'
    ORDER BY class DESC, vruntime, pid LIMIT 1);
END;

-- 11. And the other half of the context switch.
CREATE TRIGGER restore AFTER INSERT ON interrupt BEGIN
  UPDATE cpu SET
    rax = p.rax, rbx = p.rbx, rcx = p.rcx, rdx = p.rdx, rsi = p.rsi,
    rdi = p.rdi, rbp = p.rbp, r8 = p.r8, r9 = p.r9, r10 = p.r10,
    r11 = p.r11, r12 = p.r12, r13 = p.r13, r14 = p.r14, r15 = p.r15,
    rip = p.rip, cs = p.cs, rflags = p.rflags, rsp = p.rsp, ss = p.ss,
    cr3 = p.cr3
  FROM process p
  WHERE p.pid = (SELECT pid FROM current);
END;

SELECT base, pitch, width FROM screen;
SELECT count(*) AS free_frames, min(address) AS first FROM frame;
