-- The process list. `make SQL=processes run-bios`
--
-- Keys: H hare, T tortoise, C clock, W worker, X crasher, V vandal, F family,
-- B bomb start one; 1..9 kill the process on that line.

CREATE TABLE color (state TEXT, rgb INT);
CREATE TABLE cursor (at INT);
CREATE TABLE decimal (place INT, unit INT);
INSERT INTO cursor VALUES (0);

-- A slot is a line of the screen here, and there are nine of them.
DELETE FROM slot WHERE i > 9;

INSERT INTO request (id, program) VALUES
  (1, 'HARE'), (2, 'TORTOISE'), (3, 'CLOCK'), (4, 'WORKER'), (5, 'CRASHER');

-- ---------------------------------------------------------------- screen ---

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
  JOIN dot p ON p.i >= 0
  JOIN half v ON v.i >= 0;

-- The keyboard asks for programs, and kills by line. It can't ask for more
-- than 32 ahead: a table that is full is a trap, and that the kernel's end.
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
    WHERE slot = (SELECT value FROM scancode) - 1;
END;

-- What processes write goes under the list.
CREATE TRIGGER console AFTER INSERT ON interrupt
WHEN (SELECT count(*) FROM written) > 0 BEGIN
  INSERT INTO phys (address, value)
    SELECT s.base + (264 + (cursor.at / 50) * 16 + (b.i / 6) * 2 + v.i) * s.pitch
             + (8 + (cursor.at % 50) * 6 + b.i % 6) * 8,
           ((g.bits >> b.i) & 1) * 72057589759737855
    FROM written w
    JOIN glyph g ON g.code = w.code
    JOIN screen s ON s.base > 0
    JOIN cursor ON cursor.at >= 0
    JOIN dot b ON b.i >= 0
    JOIN half v ON v.i >= 0;
  UPDATE cursor SET at = (at + 1) % 150;
  DELETE FROM written;
END;

-- A line whose process is going is cleared.
CREATE TRIGGER clear AFTER INSERT ON interrupt
WHEN (SELECT count(*) FROM process
      WHERE state IN ('EXITED', 'KILLED', 'CRASHED')) > 0 BEGIN
  INSERT INTO phys (address, value)
    SELECT s.base + (16 + p.slot * 24 + y.i) * s.pitch + x.i * 8, 0
    FROM process p, screen s, n y, n x
    WHERE p.state IN ('EXITED', 'KILLED', 'CRASHED')
      AND y.i < 16 AND x.i < s.width / 2;
END;

-- Four times a second, the list.
CREATE TRIGGER draw AFTER INSERT ON interrupt
WHEN NEW.vector = 32 AND (SELECT tick FROM clock) % 25 = 0 BEGIN
  UPDATE process SET state = 'RUNNING' WHERE pid = (SELECT pid FROM current);

  INSERT INTO phys (address, value)
    SELECT s.base + (16 + p.slot * 24 + (b.i / 6) * 2 + v.i) * s.pitch
             + (8 + c.i * 6 + b.i % 6) * 8,
           ((g.bits >> b.i) & 1) * color.rgb * 4294967297
    FROM process p
    JOIN screen s ON p.class = 1
    JOIN color ON color.state = p.state
    JOIN n c ON c.i < 26
    JOIN glyph g ON g.ch = CASE
      WHEN c.i = 0 THEN substr('0123456789', p.slot + 1, 1)
      WHEN c.i = 3 THEN substr('0123456789', p.pid / 10 % 10 + 1, 1)
      WHEN c.i = 4 THEN substr('0123456789', p.pid % 10 + 1, 1)
      WHEN c.i BETWEEN 6 AND 14 AND c.i - 5 <= length(p.name)
        THEN substr(p.name, c.i - 5, 1)
      WHEN c.i BETWEEN 16 AND 23 AND c.i - 15 <= length(p.state)
        THEN substr(p.state, c.i - 15, 1)
      ELSE ' ' END
    JOIN dot b ON b.i >= 0
    JOIN half v ON v.i >= 0;

  INSERT INTO phys (address, value)
    SELECT s.base + (16 + p.slot * 24 + (b.i / 6) * 2 + v.i) * s.pitch
             + (8 + (26 + d.place) * 6 + b.i % 6) * 8,
           ((g.bits >> b.i) & 1) * color.rgb * 4294967297
    FROM process p
    JOIN screen s ON p.class = 1
    JOIN color ON color.state = p.state
    JOIN decimal d ON d.place >= 0
    JOIN glyph g ON g.code = 48 + p.ticks / d.unit % 10
    JOIN dot b ON b.i >= 0
    JOIN half v ON v.i >= 0;

  -- A bar: two pixels for each hundredth of the last second.
  INSERT INTO phys (address, value)
    SELECT s.base + (18 + p.slot * 24 + y.i) * s.pitch + (206 + x.i) * 8,
           CASE WHEN x.i < p.share THEN color.rgb ELSE 2105376 END * 4294967297
    FROM process p
    JOIN screen s ON p.class = 1
    JOIN color ON color.state = p.state
    JOIN n y ON y.i < 10
    JOIN n x ON x.i < 100;
END;

-- And every five seconds the same on the debug port.
CREATE TRIGGER report AFTER INSERT ON interrupt
WHEN NEW.vector = 32 AND (SELECT tick FROM clock) % 500 = 0 BEGIN
  SELECT pid, name, state, weight, ticks, share, vruntime
    FROM process ORDER BY class, pid;
END;
