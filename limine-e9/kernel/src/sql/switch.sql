-- The end of every interrupt: who is done goes, who was asked for comes, and
-- the CPU goes to whoever is next.

-- Whoever is done gives everything back.
CREATE TRIGGER reap AFTER INSERT ON interrupt
WHEN (SELECT count(*) FROM process
      WHERE state IN ('EXITED', 'KILLED', 'CRASHED')) > 0 BEGIN
  SELECT pid, name, state, ticks FROM process
    WHERE state IN ('EXITED', 'KILLED', 'CRASHED');
  UPDATE frame SET pid = NULL, part = NULL FROM process p
    WHERE frame.pid = p.pid AND p.state IN ('EXITED', 'KILLED', 'CRASHED');
  UPDATE slot SET pid = NULL FROM process p
    WHERE slot.pid = p.pid AND p.state IN ('EXITED', 'KILLED', 'CRASHED');
  UPDATE request SET id = NULL FROM process p
    WHERE request.parent = p.pid
      AND p.state IN ('EXITED', 'KILLED', 'CRASHED');
  DELETE FROM request WHERE id IS NULL;
  DELETE FROM process WHERE state IN ('EXITED', 'KILLED', 'CRASHED');
END;

-- Starts one of those asked for, when there is a slot and memory for it.
-- Until then the request waits in its table. A fork is the same, but that
-- memory and registers are the parent's and not a program's.
CREATE TRIGGER start AFTER INSERT ON interrupt
WHEN (SELECT count(*) FROM request) > 0
 AND (SELECT count(*) FROM slot WHERE pid IS NULL) > 0
 AND (SELECT count(*) FROM frame WHERE pid IS NULL) >= 6 BEGIN
  DELETE FROM starting;
  INSERT INTO starting
    SELECT c.next_pid, l.i, r.program, r.parent FROM clock c, slot l, request r
    WHERE l.i = (SELECT min(i) FROM slot WHERE pid IS NULL)
      AND r.id = (SELECT min(id) FROM request);
  DELETE FROM request WHERE id = (SELECT min(id) FROM request);
  UPDATE clock SET next_pid = next_pid + 1;
  UPDATE slot SET pid = s.pid FROM starting s WHERE slot.i = s.slot;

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
    JOIN program p ON p.name = s.program
    JOIN code c ON c.program = p.image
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
    SELECT s.pid, s.program, 'READY', s.slot, 1, p.weight,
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
    SELECT s.pid, p.name, 'READY', s.slot, p.class, p.weight, p.vruntime,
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

-- The scheduler.
CREATE TRIGGER schedule AFTER INSERT ON interrupt BEGIN
  UPDATE process SET state = 'READY' WHERE state = 'RUNNING';
  UPDATE current SET pid = (
    SELECT pid FROM process WHERE state = 'READY'
    ORDER BY class DESC, vruntime, pid LIMIT 1);
END;

-- And the other half of the context switch.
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
