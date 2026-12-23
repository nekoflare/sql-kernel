-- The shell. `make SQL=shell run-bios`, or `make distro`
--
-- Type SQL at it. What reads the SQL, and what carries it out, is SQL too:
--
--   lex     the line's characters are rows; a recursive CTE makes tokens
--   parse   the grammar is a table, `rule`; an expression becomes postfix
--   check   names are looked up, and the work is written down
--   load    the tables are read, one a step
--   eval    one instruction a step, on every row at once: the stack of the
--           evaluator is a table, and an operator joins it with itself
--   finish  the changes are made, or the rows printed, one a step
--
-- A step is a system call of the process SHELL, which does nothing else. So
-- a long query is preempted like any program, and DELETE FROM process kills
-- the shell that is carrying it out. There is one evaluator, and programs
-- written in SQL are processes that take turns at it with the shell: a
-- statement is done before the next one is begun, whoever says it. disk.sql has what happens before the first
-- prompt and after a statement: the tables are kept on a disk, if there is one.
--
-- A value is two columns, n and s, a number or a text, both NULL for NULL.
-- So arithmetic on a text is NULL, not a trap: nothing typed here may be one.

-- --------------------------------------------------------------- console ---

CREATE TABLE console (cols INT, lines INT, line INT, status INT);
CREATE TABLE out (line INT, x INT, text TEXT, rgb INT);   -- to be printed
CREATE TABLE input (text TEXT, shift INT, back INT, dirty INT, drawn INT,
  prompt TEXT);
CREATE TABLE shown (i INT, bits INT, rgb INT);
CREATE TABLE typed (ch TEXT);
CREATE TABLE history (id INT, text TEXT);
CREATE TABLE keymap (code INT, plain TEXT, shifted TEXT);

INSERT INTO console SELECT width / 12, height / 20 - 1, 0, 0 FROM screen;
INSERT INTO input VALUES ('', 0, 0, 1, 0, '');

INSERT INTO keymap VALUES
  (2, '1', '!'), (3, '2', '@'), (4, '3', '#'), (5, '4', '$'), (6, '5', '%'),
  (7, '6', '^'), (8, '7', '&'), (9, '8', '*'), (10, '9', '('), (11, '0', ')'),
  (12, '-', '_'), (13, '=', '+'), (16, 'q', 'Q'), (17, 'w', 'W'),
  (18, 'e', 'E'), (19, 'r', 'R'), (20, 't', 'T'), (21, 'y', 'Y'),
  (22, 'u', 'U'), (23, 'i', 'I'), (24, 'o', 'O'), (25, 'p', 'P'),
  (26, '[', '{'), (27, ']', '}'), (30, 'a', 'A'), (31, 's', 'S'),
  (32, 'd', 'D'), (33, 'f', 'F'), (34, 'g', 'G'), (35, 'h', 'H'),
  (36, 'j', 'J'), (37, 'k', 'K'), (38, 'l', 'L'), (39, ';', ':'),
  (40, '''', '"'), (41, '`', '~'), (43, '\', '|'), (44, 'z', 'Z'),
  (45, 'x', 'X'), (46, 'c', 'C'), (47, 'v', 'V'), (48, 'b', 'B'),
  (49, 'n', 'N'), (50, 'm', 'M'), (51, ',', '<'), (52, '.', '>'),
  (53, '/', '?'), (55, '*', '*'), (57, ' ', ' ');

INSERT INTO phys (address, value)
  SELECT s.base + y.i * s.pitch + x.i * 8, 0
  FROM screen s, n y, n x
  WHERE y.i < s.height AND x.i < s.width / 2;

INSERT INTO out VALUES
  (0, 0, 'SQL-OS', 5308240),
  (0, 7, 'the shell is SQL, and so is the kernel.', 12632256),
  (1, 0, 'help says what there is.', 8421504), (2, 0, '', 0);

-- ------------------------------------------------------------- the state ---

CREATE TABLE sh (
  mode TEXT, line TEXT, error TEXT,
  at INT, state TEXT, clause TEXT, item INT, start INT, tuple INT,
  verb TEXT, tab TEXT, lim INT, keys INT, agg INT,
  unit INT, pc INT, d INT, x INT, done INT,
  quiet INT,          -- 1: it is the disk that is typing, 2: it is a program
  pid INT, nap INT, optional INT
);
INSERT INTO sh (mode, quiet) VALUES ('boot', 0);

-- Whose statement it is: `sh.pid` is a program's process, or NULL for the
-- shell's. What was typed waits in `said`, and goes before the programs, which
-- have a number each (`turn`) from when they asked.
CREATE TABLE said (text TEXT);
CREATE TABLE script (program TEXT, i INT, text TEXT);
CREATE TABLE run (pid INT, program TEXT, at INT, times INT, turn INT,
  alive INT);
CREATE TABLE taker (pid INT, text TEXT, quiet INT);
CREATE TABLE piece (nr INT, i INT);     -- where a program's statements end

-- Statements that aren't on the disk yet, or for good if there is none: then
-- the oldest are given up when they get many, and `lost` is that some were.
CREATE TABLE journal (id INT, text TEXT);
CREATE TABLE disk (
  present INT, sectors INT, ready INT,     -- ready: there is a database on it
  made INT, seq INT, fresh INT,            -- its generation, its last record
  lost INT, lba INT, kind TEXT, found INT  -- the sector being read, what it is
);
INSERT INTO disk VALUES (0, 0, 0, 0, 0, 0, 0, 0, NULL, 0);

CREATE TABLE ch (i INT, c TEXT, class TEXT, pair INT);
CREATE TABLE lexed (i INT, st TEXT, start INT);
CREATE TABLE token (i INT, kind TEXT, key TEXT, text TEXT, n INT);
CREATE TABLE now (
  i INT, key TEXT, kind TEXT, text TEXT, n INT,
  action TEXT, next TEXT, clause TEXT, prec INT, top TEXT, top_prec INT,
  was TEXT
);
CREATE TABLE op (d INT, name TEXT, prec INT);
CREATE TABLE names (i INT, name TEXT, ok INT);        -- columns written out
CREATE TABLE plan (                                   -- the postfix code
  i INT, clause TEXT, item INT, kind TEXT, n INT, s TEXT, inside INT, ok INT,
  src INT
);
CREATE TABLE unit (clause TEXT, item INT, name TEXT, alias INT);  -- expressions
CREATE TABLE work (id INT, clause TEXT, item INT);      -- not evaluated yet
CREATE TABLE ins (i INT, kind TEXT, n INT, s TEXT, src INT); -- this step's code

-- Looking names up: the tables after FROM, and what they have.
CREATE TABLE source (i INT, tab TEXT, alias TEXT, optional INT, loaded INT,
  known INT);
CREATE TABLE visible (src INT, name TEXT, whole TEXT);
CREATE TABLE hits (clause TEXT, item INT, i INT);     -- could be more than one
CREATE TABLE spread (i INT, src INT, name TEXT);
CREATE TABLE ranked (pos INT, item INT, name TEXT, alias INT);
CREATE TABLE alone (clause TEXT, item INT, i INT);
CREATE TABLE meant (clause TEXT, item INT, i INT, inside INT, target INT);
CREATE TABLE draft (clause TEXT, item INT, i INT, what TEXT);
CREATE TABLE coded (seq INT, clause TEXT, item INT, i INT, what TEXT);
CREATE TABLE span (clause TEXT, item INT, first INT, size INT);
CREATE TABLE same (first INT, size INT);
CREATE TABLE covered (clause TEXT, item INT, i INT);
CREATE TABLE keycol (src INT, name TEXT);
CREATE TABLE equal (clause TEXT, item INT, i INT);    -- a = b, and has to be
CREATE TABLE linked (nr INT, src INT, col TEXT, other INT, othercol TEXT);

-- The rows. One of a join is made of a row of each table: `member` says which
-- (NULL: none, after LEFT JOIN). Rows of tables are above 0. A group is a row
-- of its own, below 1, made of what its first row is made of.
CREATE TABLE want (src INT, tab TEXT, size INT, width INT);
CREATE TABLE cell (src INT, row INT, col TEXT, n INT, s TEXT, live INT);
CREATE TABLE srcrow (src INT, row INT);
CREATE TABLE rowset (row INT, keep INT, grp INT);
CREATE TABLE member (row INT, src INT, base INT, live INT);
CREATE TABLE pair (row INT, old INT, base INT);       -- a join being made
CREATE TABLE prior (row INT, hit INT);
CREATE TABLE former (row INT, src INT, base INT);
CREATE TABLE sorted_out (row INT, old INT, key TEXT);
CREATE TABLE bucket (old INT, key TEXT, rep INT);
CREATE TABLE stack (row INT, d INT, n INT, s TEXT);
CREATE TABLE tmp (row INT, n INT, s TEXT);
CREATE TABLE total (row INT, n INT, s TEXT);
CREATE TABLE result (row INT, item INT, col TEXT, n INT, s TEXT);
CREATE TABLE head (item INT, name TEXT, x INT, width INT);
CREATE TABLE sorted (row INT, item INT, n INT, s TEXT); -- by what to sort
CREATE TABLE downward (item INT);       -- the keys that are DESC
CREATE TABLE picked (row INT, keep INT, n INT, s TEXT);

-- What there is to query. The kinds: 'user' tables live in `stored`; of the
-- kernel's own, `process` can be changed and the others only read.
CREATE TABLE tab (id INT, name TEXT, kind TEXT);
CREATE TABLE col (tab TEXT, i INT, name TEXT);
CREATE TABLE stored (tab TEXT, row INT, col TEXT, n INT, s TEXT, dead INT);
CREATE TABLE serial (tab INT, row INT);

INSERT INTO serial VALUES (100, 1);
INSERT INTO tab VALUES
  (1, 'tables', 'kernel'), (2, 'columns', 'kernel'), (3, 'process', 'live'),
  (4, 'program', 'kernel'), (5, 'frame', 'kernel'),
  (6, 'memory_map', 'kernel'), (7, 'boot_info', 'kernel'),
  (8, 'clock', 'kernel'), (9, 'grammar', 'kernel'), (10, 'history', 'kernel'),
  (11, 'disk', 'kernel'), (12, 'script', 'kernel');
INSERT INTO col VALUES
  ('tables', 0, 'name'), ('tables', 1, 'kind'),
  ('columns', 0, 'tab'), ('columns', 1, 'i'), ('columns', 2, 'name'),
  ('process', 0, 'pid'), ('process', 1, 'name'), ('process', 2, 'state'),
  ('process', 3, 'weight'), ('process', 4, 'ticks'), ('process', 5, 'share'),
  ('process', 6, 'vruntime'), ('process', 7, 'rip'), ('process', 8, 'cr3'),
  ('program', 0, 'name'), ('program', 1, 'weight'),
  ('frame', 0, 'address'), ('frame', 1, 'pid'), ('frame', 2, 'part'),
  ('memory_map', 0, 'base'), ('memory_map', 1, 'length'),
  ('memory_map', 2, 'type'),
  ('boot_info', 0, 'bootloader'), ('boot_info', 1, 'version'),
  ('boot_info', 2, 'firmware'), ('boot_info', 3, 'width'),
  ('boot_info', 4, 'height'), ('boot_info', 5, 'cr3'),
  ('clock', 0, 'tick'), ('clock', 1, 'booted'),
  ('grammar', 0, 'state'), ('grammar', 1, 'token'), ('grammar', 2, 'action'),
  ('grammar', 3, 'next'),
  ('history', 0, 'id'), ('history', 1, 'text'),
  ('disk', 0, 'sectors'), ('disk', 1, 'statements'), ('disk', 2, 'made'),
  ('script', 0, 'program'), ('script', 1, 'i'), ('script', 2, 'statement');

-- ----------------------------------------------------------- the grammar ---
--
-- In `state`, `key` does `action` and leads to `next`. A key is a word in
-- lower case or a sign, or for a kind of token #name, #num, #str, #end. Where
-- a rule has a clause, an expression of that clause begins. The state `run`
-- is the end of a statement.

CREATE TABLE rule (
  id INT, state TEXT, key TEXT, action TEXT, next TEXT, clause TEXT
);
INSERT INTO rule VALUES
  (1, 'start', '#end', 'go', 'nothing', NULL),
  (2, 'start', 'select', 'verb', 'operand', 'item'),
  (3, 'start', 'insert', 'verb', 'into', NULL),
  (4, 'start', 'update', 'verb', 'update', NULL),
  (5, 'start', 'delete', 'verb', 'delete', NULL),
  (6, 'start', 'create', 'verb', 'create', NULL),
  (7, 'start', 'drop', 'verb', 'drop', NULL),
  (8, 'start', 'help', 'verb', 'end', NULL),
  (9, 'start', 'clear', 'verb', 'end', NULL),
  (10, 'end', '#end', 'go', 'run', NULL),

  (11, 'operand', '#num', 'value', 'operator', NULL),
  (12, 'operand', '#str', 'value', 'operator', NULL),
  (13, 'operand', 'null', 'value', 'operator', NULL),
  (14, 'operand', '#name', 'name', 'operator', NULL),
  (15, 'operand', '*', 'star', 'operator', NULL),
  (16, 'operand', '(', 'open', 'operand', NULL),
  (17, 'operand', '-', 'unary', 'operand', NULL),
  (18, 'operand', 'not', 'unary', 'operand', NULL),
  (19, 'operand', '+', 'go', 'operand', NULL),
  (20, 'operator', 'is', 'is', 'is', NULL),
  (21, 'is', 'null', 'test', 'operator', NULL),
  (22, 'is', 'not', 'go', 'is not', NULL),
  (23, 'is not', 'null', 'test', 'operator', NULL),

  (91, 'operator', 'in', 'is', 'in', NULL),
  (92, 'operator', 'not', 'is', 'negated', NULL),
  (93, 'negated', 'in', 'go', 'not in', NULL),
  (94, 'negated', 'like', 'unlike', 'operand', NULL),
  (95, 'in', '(', 'list', 'operand', NULL),
  (96, 'not in', '(', 'list', 'operand', NULL),

  (24, 'from', '#name', 'source', 'source', NULL),
  (97, 'source', 'as', 'go', 'called', NULL),
  (98, 'called', '#name', 'rename', 'tail', NULL),
  (99, 'source', '#name', 'rename', 'tail', NULL),
  (100, 'tail', 'on', 'go', 'operand', 'on'),
  (101, 'tail', ',', 'go', 'from', NULL),
  (102, 'tail', 'join', 'go', 'from', NULL),
  (103, 'tail', 'inner', 'go', 'join', NULL),
  (104, 'tail', 'cross', 'go', 'join', NULL),
  (105, 'tail', 'left', 'go', 'left', NULL),
  (106, 'left', 'outer', 'go', 'left outer', NULL),
  (107, 'left', 'join', 'optional', 'from', NULL),
  (121, 'left outer', 'join', 'optional', 'from', NULL),
  (108, 'join', 'join', 'go', 'from', NULL),
  (25, 'tail', 'where', 'go', 'operand', 'where'),
  (109, 'tail', 'group', 'go', 'group', NULL),
  (110, 'group', 'by', 'go', 'operand', 'key'),
  (111, 'tail', 'having', 'go', 'operand', 'having'),
  (26, 'tail', 'order', 'go', 'by', NULL),
  (27, 'tail', 'limit', 'go', 'limit', NULL),
  (28, 'tail', '#end', 'go', 'run', NULL),
  (29, 'by', 'by', 'go', 'operand', 'order'),
  (30, 'sorted', 'limit', 'go', 'limit', NULL),
  (68, 'sorted', ',', 'go', 'operand', 'order'),
  (31, 'sorted', '#end', 'go', 'run', NULL),
  (32, 'limit', '#num', 'limit', 'end', NULL),

  (33, 'into', 'into', 'go', 'target', NULL),
  (34, 'target', '#name', 'tab', 'columns', NULL),
  (35, 'columns', '(', 'go', 'column', NULL),
  (36, 'columns', 'values', 'go', 'tuple', NULL),
  (37, 'column', '#name', 'column', 'column,', NULL),
  (38, 'column,', ',', 'go', 'column', NULL),
  (39, 'column,', ')', 'go', 'values', NULL),
  (40, 'values', 'values', 'go', 'tuple', NULL),
  (41, 'tuple', '(', 'tuple', 'operand', 'value'),
  (42, 'tuple,', ',', 'go', 'tuple', NULL),
  (43, 'tuple,', '#end', 'go', 'run', NULL),

  (44, 'update', '#name', 'tab', 'set', NULL),
  (45, 'set', 'set', 'go', 'assign', NULL),
  (46, 'assign', '#name', 'column', '=', NULL),
  (47, '=', '=', 'go', 'operand', 'set'),

  (48, 'delete', 'from', 'go', 'victim', NULL),
  (49, 'victim', '#name', 'tab', 'which', NULL),
  (50, 'which', 'where', 'go', 'operand', 'where'),
  (51, 'which', '#end', 'go', 'run', NULL),

  (52, 'create', 'table', 'go', 'new', NULL),
  (90, 'create', 'database', 'verb', 'end', NULL),
  (53, 'new', '#name', 'tab', 'define', NULL),
  (54, 'define', '(', 'go', 'field', NULL),
  (55, 'field', '#name', 'column', 'type', NULL),
  (56, 'type', '#name', 'go', 'type', NULL),
  (57, 'type', ',', 'go', 'field', NULL),
  (58, 'type', ')', 'go', 'end', NULL),
  (59, 'drop', 'table', 'go', 'dropped', NULL),
  (60, 'dropped', '#name', 'tab', 'end', NULL),

  (112, 'create', 'program', 'verb', 'program', NULL),
  (113, 'program', '#name', 'tab', 'as', NULL),
  (114, 'as', 'as', 'go', 'body', NULL),
  (115, 'drop', 'program', 'erase', 'dropped', NULL),
  (116, 'start', 'sleep', 'verb', 'limit', NULL),
  (117, 'start', 'repeat', 'verb', 'times', NULL),
  (118, 'times', '#num', 'limit', 'end', NULL),
  (119, 'times', '#end', 'go', 'run', NULL),

-- What may follow an expression depends on whose it is: these states are the
-- clause's name after the word `after`.
  (70, 'after item', ',', 'finish', 'operand', 'item'),
  (71, 'after item', 'from', 'finish', 'from', NULL),
  (85, 'after item', 'as', 'finish', 'alias', NULL),
  (86, 'alias', '#name', 'alias', 'aliased', NULL),
  (87, 'aliased', ',', 'go', 'operand', 'item'),
  (88, 'aliased', 'from', 'go', 'from', NULL),
  (89, 'aliased', '#end', 'go', 'run', NULL),
  (72, 'after item', '#end', 'finish', 'run', NULL),
  (69, 'after order', ',', 'finish', 'operand', 'order'),
  (76, 'after order', 'asc', 'finish', 'sorted', NULL),
  (77, 'after order', 'desc', 'finish', 'sorted', NULL),
  (78, 'after order', 'limit', 'finish', 'limit', NULL),
  (79, 'after order', '#end', 'finish', 'run', NULL),
  (80, 'after value', ',', 'finish', 'operand', 'value'),
  (81, 'after value', ')', 'finish', 'tuple,', NULL),
  (82, 'after set', ',', 'finish', 'assign', 'set'),
  (83, 'after set', 'where', 'finish', 'operand', 'where'),
  (84, 'after set', '#end', 'finish', 'run', NULL),
  (120, 'after key', ',', 'finish', 'operand', 'key');

-- After a table's name comes what comes after its other name; and what ends
-- the clauses of a SELECT is what is left of that, too.
INSERT INTO rule
  SELECT id + 100, 'source', key, action, next, clause FROM rule
  WHERE state = 'tail';
INSERT INTO rule
  SELECT id + 200, 'after on', key, 'finish', next, clause
  FROM rule WHERE state = 'tail' AND key <> 'on';
INSERT INTO rule
  SELECT id + 300, 'after where', key, 'finish', next, clause
  FROM rule WHERE state = 'tail' AND key IN ('group', 'having', 'order', 'limit', '#end');
INSERT INTO rule
  SELECT id + 400, 'after key', key, 'finish', next, clause
  FROM rule WHERE state = 'tail' AND key IN ('having', 'order', 'limit', '#end');
INSERT INTO rule
  SELECT id + 500, 'after having', key, 'finish', next, clause
  FROM rule WHERE state = 'tail' AND key IN ('order', 'limit', '#end');

CREATE TABLE operator (name TEXT, prec INT);
INSERT INTO operator VALUES
  ('or', 1), ('and', 2), ('=', 5), ('<>', 5), ('!=', 5), ('<', 5), ('<=', 5),
  ('>', 5), ('>=', 5), ('like', 5), ('||', 7), ('+', 8), ('-', 8), ('*', 9),
  ('/', 9), ('%', 9), ('^', 10);
CREATE TABLE function (name TEXT, agg INT);
INSERT INTO function VALUES
  ('count', 1), ('sum', 1), ('min', 1), ('max', 1), ('length', 0),
  ('upper', 0), ('lower', 0), ('abs', 0);
CREATE TABLE reserved (word TEXT);
INSERT INTO reserved VALUES
  ('select'), ('insert'), ('update'), ('delete'), ('create'), ('drop'),
  ('from'), ('where'), ('order'), ('by'), ('limit'), ('into'), ('values'),
  ('set'), ('table'), ('and'), ('or'), ('not'), ('null'), ('is'), ('like'),
  ('asc'), ('desc'), ('as');

INSERT INTO program VALUES ('SHELL', 8, 0, 'SHELL');
INSERT INTO request (id, program) VALUES (1, 'SHELL');

-- -------------------------------------------------------------- keyboard ---

CREATE TRIGGER keyboard AFTER INSERT ON interrupt WHEN NEW.vector = 33 BEGIN
  DELETE FROM scancode;
  INSERT INTO scancode SELECT value FROM io_8_read WHERE port = 96;
  INSERT INTO io_8_write (port, value) VALUES (32, 32);
  UPDATE input SET dirty = 1, shift = CASE (SELECT value FROM scancode)
    WHEN 42 THEN 1 WHEN 54 THEN 1 WHEN 170 THEN 0 WHEN 182 THEN 0
    ELSE shift END;
  DELETE FROM typed;
  INSERT INTO typed
    SELECT CASE WHEN i.shift = 1 THEN k.shifted ELSE k.plain END
    FROM keymap k JOIN input i ON k.code = (SELECT value FROM scancode)
    WHERE length(i.text) < 200;
  UPDATE input SET text = text || (SELECT ch FROM typed)
    WHERE (SELECT count(*) FROM typed) = 1;
  UPDATE input SET text = substr(text, 1, length(text) - 1)
    WHERE (SELECT value FROM scancode) = 14 AND length(text) > 0;
  -- Up and down: what was typed before.
  UPDATE input SET back = back + 1
    WHERE (SELECT value FROM scancode) = 72
      AND back < (SELECT count(*) FROM history);
  UPDATE input SET back = back - 1
    WHERE (SELECT value FROM scancode) = 80 AND back > 0;
  UPDATE input SET text = CASE WHEN back = 0 THEN '' ELSE (
      SELECT text FROM history
      WHERE id = (SELECT max(id) + 1 FROM history) - (SELECT back FROM input)
    ) END
    WHERE (SELECT value FROM scancode) IN (72, 80);
END;

CREATE TRIGGER enter AFTER INSERT ON interrupt
WHEN NEW.vector = 33 AND (SELECT value FROM scancode) = 28
 AND (SELECT count(*) FROM said) = 0 BEGIN
  INSERT INTO said SELECT text FROM input;
  INSERT INTO history
    SELECT coalesce((SELECT max(id) FROM history), 0) + 1, text FROM input
    WHERE length(trim(text)) > 0;
  DELETE FROM history WHERE id <= (SELECT max(id) FROM history) - 100;
  UPDATE input SET text = '', back = 0;
END;

-- ------------------------------------------------------------------ steps ---

-- The mode, when this interrupt is a step of the process whose statement it
-- is; `busy`, when it is another's.
CREATE TABLE step (mode TEXT);
CREATE TRIGGER step AFTER INSERT ON interrupt BEGIN
  DELETE FROM step;
  INSERT INTO step SELECT CASE
      WHEN sh.mode = 'idle' THEN 'idle'
      WHEN sh.pid = p.pid OR (sh.pid IS NULL AND p.name = 'SHELL') THEN sh.mode
      ELSE 'busy' END
    FROM cpu JOIN sh ON NEW.vector = 128 AND cpu.rax = 6
    JOIN process p ON p.pid = (SELECT pid FROM current);
END;

-- A program asks for its turn.
CREATE TRIGGER ask AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) IN ('idle', 'busy') BEGIN
  INSERT INTO run
    SELECT p.pid, p.name, 0, 0, NULL, 1 FROM process p
    WHERE p.pid = (SELECT pid FROM current) AND p.name <> 'SHELL'
      AND (SELECT count(*) FROM run
           WHERE pid = (SELECT pid FROM current)) = 0;
  UPDATE run SET turn = coalesce((SELECT max(turn) FROM run), 0) + 1
    WHERE pid = (SELECT pid FROM current) AND turn IS NULL;
  UPDATE process SET state = 'WAITING'
    WHERE pid = (SELECT pid FROM current)
      AND (SELECT mode FROM step) = 'busy';
END;

-- Nobody's statement is being carried out: whose is next? Who has none stands
-- still until `wake`, and a program that has no more is done.
CREATE TRIGGER take AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'idle' BEGIN
  DELETE FROM taker;
  INSERT INTO taker SELECT NULL, said.text, 0 FROM said
    WHERE (SELECT name FROM process WHERE pid = (SELECT pid FROM current)) = 'SHELL';
  INSERT INTO taker SELECT r.pid, c.text, 2
    FROM run r JOIN script c ON c.program = r.program AND c.i = r.at + 1
    WHERE r.pid = (SELECT pid FROM current)
      AND r.turn = (SELECT min(turn) FROM run)
      AND (SELECT count(*) FROM said) = 0;

  INSERT INTO out SELECT 0, 0, 'sql> ', 5308240 FROM taker WHERE pid IS NULL;
  INSERT INTO out SELECT 0, 5, substr(text, 1, cols - 5), 16777215
    FROM taker, console WHERE pid IS NULL;
  INSERT INTO out SELECT 1, 0, substr(text, cols - 4), 16777215
    FROM taker, console WHERE pid IS NULL AND length(text) > cols - 5;
  DELETE FROM said WHERE (SELECT count(*) FROM taker WHERE pid IS NULL) = 1;

  DELETE FROM sh WHERE (SELECT count(*) FROM taker) = 1;
  INSERT INTO sh (mode, pid, quiet, line, state, item, tuple, keys, agg, d, x, done)
    SELECT 'lex', pid, quiet, text || ' ', 'start', 0, 0, 0, 0, 0, 0, 0
    FROM taker;
  UPDATE process SET state = 'WAITING'
    WHERE pid = (SELECT pid FROM current) AND (SELECT count(*) FROM taker) = 0;
  UPDATE process SET state = 'EXITED' FROM run r
    WHERE process.pid = (SELECT pid FROM current) AND r.pid = process.pid
      AND r.at >= (SELECT count(*) FROM run r2 JOIN script c
                     ON c.program = r2.program
                   WHERE r2.pid = (SELECT pid FROM current));
  UPDATE run SET at = at + 1, turn = NULL FROM taker WHERE taker.pid = run.pid;
END;

CREATE TRIGGER lex AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'lex' BEGIN
  DELETE FROM ch; DELETE FROM lexed; DELETE FROM token; DELETE FROM op;
  DELETE FROM names; DELETE FROM plan; DELETE FROM unit; DELETE FROM work;
  DELETE FROM ins; DELETE FROM cell; DELETE FROM rowset; DELETE FROM stack;
  DELETE FROM source; DELETE FROM visible; DELETE FROM hits;
  DELETE FROM spread; DELETE FROM ranked; DELETE FROM alone;
  DELETE FROM meant; DELETE FROM draft; DELETE FROM coded; DELETE FROM span;
  DELETE FROM same; DELETE FROM covered; DELETE FROM keycol; DELETE FROM equal;
  DELETE FROM linked; DELETE FROM srcrow; DELETE FROM member;
  DELETE FROM pair; DELETE FROM prior; DELETE FROM former;
  DELETE FROM result; DELETE FROM head; DELETE FROM sorted;
  DELETE FROM downward;

  INSERT INTO ch
    SELECT n.i, substr(sh.line, n.i, 1), 'sign',
           CASE WHEN n.i > 1 AND substr(sh.line, n.i - 1, 2)
                IN ('<=', '>=', '<>', '!=', '||') THEN 1 ELSE 0 END
    FROM sh JOIN n ON n.i BETWEEN 1 AND length(sh.line);
  UPDATE ch SET class = CASE
      WHEN c = ' ' THEN 'space' WHEN c = '''' THEN 'quote'
      WHEN c BETWEEN '0' AND '9' THEN 'digit' ELSE 'word' END
    WHERE c IN (' ', '''', '_') OR c BETWEEN '0' AND '9'
       OR lower(c) BETWEEN 'a' AND 'z';

  -- For every character what it is part of, and where that started: a word
  -- (which may have a dot in it: whose column it is), a number, a string (q, and Q after a
  -- quote that may be its last), a sign, or nothing.
  INSERT INTO lexed WITH RECURSIVE walk(i, st, start) AS (
    SELECT 0, '', 0
    UNION ALL
    SELECT ch.i,
      CASE WHEN w.st = 'q' THEN CASE ch.class WHEN 'quote' THEN 'Q' ELSE 'q' END
           WHEN w.st = 'Q' AND ch.class = 'quote' THEN 'q'
           WHEN w.st = 'w' AND (ch.class = 'digit' OR ch.c = '.') THEN 'w'
           ELSE CASE ch.class WHEN 'space' THEN '' WHEN 'quote' THEN 'q'
                WHEN 'word' THEN 'w' WHEN 'digit' THEN 'n' ELSE 's' END END,
      CASE WHEN w.st = 'q' OR (w.st = 'Q' AND ch.class = 'quote')
             OR (w.st = 'w' AND (ch.class IN ('word', 'digit') OR ch.c = '.'))
             OR (w.st = 'n' AND ch.class = 'digit')
             OR (w.st = 's' AND ch.pair = 1 AND w.start = w.i)
           THEN w.start ELSE ch.i END
    FROM walk w JOIN ch ON ch.i = w.i + 1
  ) SELECT i, st, start FROM walk;
  INSERT INTO token (i, kind, text)
    SELECT a.start, a.st, substr(sh.line, a.start, a.i - a.start + 1)
    FROM lexed a JOIN lexed b ON b.i = a.i + 1 JOIN sh ON sh.done = 0
    WHERE a.st <> '' AND b.start <> a.start;
  UPDATE token SET text = replace(substr(text, 2, length(text) - 2), '''''', '''')
    WHERE kind = 'Q';
  UPDATE token SET n = CAST(text AS INT) WHERE kind = 'n' AND length(text) < 19;
  UPDATE token SET key = CASE kind
    WHEN 'w' THEN lower(text) WHEN 'n' THEN '#num' WHEN 'Q' THEN '#str'
    ELSE CASE text WHEN ';' THEN '#end' ELSE text END END;
  INSERT INTO token VALUES (1000, 'end', '#end', 'the end', NULL);

  UPDATE sh SET mode = 'parse', at = (SELECT min(i) FROM token);
  UPDATE sh SET error = 'a string without its closing quote'
    WHERE (SELECT st FROM lexed ORDER BY i DESC LIMIT 1) = 'q';
  UPDATE sh SET error = 'numbers have 18 digits at most'
    WHERE (SELECT count(*) FROM token WHERE kind = 'n' AND n IS NULL) > 0;
  UPDATE sh SET error = 'one statement at a time'
    WHERE (SELECT min(i) FROM token WHERE key = '#end') <
          (SELECT max(i) FROM token WHERE i < 1000)
      AND CASE WHEN (SELECT key FROM token ORDER BY i LIMIT 1) = 'create'
        AND (SELECT key FROM token ORDER BY i LIMIT 1 OFFSET 1) = 'program'
        THEN 0 ELSE 1 END = 1;
END;

-- One token, or one operator that has to come off the stack before it.
CREATE TRIGGER parse AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'parse' BEGIN
  DELETE FROM now;
  INSERT INTO now (i, key, kind, text, n)
    SELECT i, key, kind, text, n FROM token WHERE i = (SELECT at FROM sh);
  UPDATE sh SET start = at WHERE state = 'operand' AND start IS NULL;

  -- What to do: by the word itself, or else as a name if it isn't reserved,
  -- or as an operator, or as what ends the expression.
  UPDATE now SET action = r.action, next = r.next, clause = r.clause
    FROM rule r WHERE r.state = (SELECT state FROM sh) AND r.key = now.key;
  UPDATE now SET action = r.action, next = r.next, clause = r.clause
    FROM rule r WHERE now.action IS NULL AND now.kind = 'w'
      AND r.state = (SELECT state FROM sh) AND r.key = '#name'
      AND (SELECT count(*) FROM reserved r2 JOIN token t ON t.key = r2.word
           WHERE t.i = (SELECT at FROM sh)) = 0;
  UPDATE now SET action = 'binary', next = 'operand', prec = o.prec
    FROM operator o
    WHERE (SELECT state FROM sh) = 'operator' AND o.name = now.key
      AND now.kind <> 'Q';
  UPDATE now SET prec = 5 WHERE action = 'is';
  UPDATE now SET action = 'close', next = 'operator'
    WHERE (SELECT state FROM sh) = 'operator' AND key = ')'
      AND (SELECT count(*) FROM op WHERE prec = 0) > 0;
  UPDATE now SET action = 'next', next = 'operand'
    WHERE (SELECT state FROM sh) = 'operator' AND key = ','
      AND (SELECT name FROM op WHERE d = (SELECT max(d) FROM op WHERE prec = 0))
          IN ('in(', 'not in(');
  UPDATE now SET action = 'binary', key = 'not like', prec = 5
    WHERE action = 'unlike';
  UPDATE now SET action = r.action, next = r.next, clause = r.clause
    FROM rule r WHERE now.action IS NULL
      AND (SELECT state FROM sh) = 'operator'
      AND r.state = 'after ' || (SELECT clause FROM sh) AND r.key = now.key
      AND (SELECT count(*) FROM op WHERE prec = 0) = 0;
  UPDATE now SET action = 'call' FROM token t
    WHERE now.action = 'name' AND t.key = '('
      AND t.i = (SELECT min(i) FROM token WHERE i > (SELECT at FROM sh));
  UPDATE now SET top = op.name, top_prec = op.prec FROM op
    WHERE op.d = (SELECT max(d) FROM op);
  UPDATE now SET was = action;
  UPDATE now SET action = 'pop' WHERE top_prec > 0 AND (
    action IN ('close', 'finish', 'next') OR
    (action IN ('binary', 'is') AND top_prec >= prec));
  UPDATE sh SET error = 'I don''t understand ' ||
      CASE (SELECT key FROM now) WHEN '#end' THEN 'a statement that ends here'
        ELSE '"' || (SELECT text FROM now) || '" there' END
    WHERE (SELECT action FROM now) IS NULL;
  UPDATE sh SET error = 'no function called ' || (SELECT key FROM now)
    WHERE (SELECT action FROM now) = 'call' AND (
      SELECT count(*) FROM function f JOIN token t ON t.key = f.name
      WHERE t.i = (SELECT at FROM sh)) = 0;

  -- Code: operands as they come, operators as they come off the stack.
  INSERT INTO plan
    SELECT coalesce((SELECT max(i) FROM plan), 0) + 1, sh.clause, sh.item,
      CASE now.action WHEN 'value' THEN 'push' WHEN 'name' THEN 'col'
        WHEN 'star' THEN CASE WHEN now.top_prec = 0 AND now.top <> '('
                          THEN 'push' ELSE 'star' END
        WHEN 'list' THEN 'push'
        WHEN 'close' THEN CASE WHEN now.top IN ('in(', 'not in(') THEN 'op'
                          ELSE 'call' END
        ELSE 'op' END,
      CASE now.action WHEN 'value' THEN now.n WHEN 'star' THEN 1
        WHEN 'list' THEN 0 END,
      CASE now.action
        WHEN 'value' THEN CASE now.kind WHEN 'Q' THEN now.text END
        WHEN 'name' THEN now.key WHEN 'pop' THEN now.top
        WHEN 'test' THEN (SELECT state FROM sh) || ' null'
        WHEN 'next' THEN 'among'
        WHEN 'close' THEN CASE WHEN now.top IN ('in(', 'not in(') THEN 'among'
          ELSE substr(now.top, 1, length(now.top) - 1) END END,
      (SELECT count(*) FROM op JOIN function f ON op.name = f.name || '('
       WHERE f.agg = 1), NULL, NULL
    FROM now, sh
    WHERE now.action IN ('value', 'name', 'star', 'pop', 'test', 'list', 'next')
       OR (now.action = 'close' AND now.top <> '(');
  -- x IN (a, b) is x, 0 (not found yet), a, among, b, among, in.
  INSERT INTO plan
    SELECT (SELECT max(i) FROM plan) + 1, sh.clause, sh.item, 'op', NULL,
      substr(now.top, 1, length(now.top) - 1), 0, NULL, NULL
    FROM now, sh WHERE now.action = 'close' AND now.top IN ('in(', 'not in(');
  -- An equation that has to hold, for tables to be joined by.
  INSERT INTO equal
    SELECT sh.clause, sh.item, (SELECT max(i) FROM plan) FROM now, sh
    WHERE now.action = 'pop' AND now.top = '=' AND sh.clause IN ('on', 'where')
      AND (now.was = 'finish' OR (now.was = 'binary' AND now.key = 'and'))
      AND (SELECT count(*) FROM op WHERE name <> 'and') = 1;
  DELETE FROM equal
    WHERE clause = (SELECT clause FROM sh) AND item = (SELECT item FROM sh)
      AND (SELECT count(*) FROM now WHERE action = 'binary' AND key = 'or') = 1
      AND (SELECT count(*) FROM op WHERE prec = 0) = 0;
  UPDATE sh SET agg = 1
    WHERE (SELECT count(*) FROM plan JOIN function f ON f.name = plan.s
           WHERE plan.kind = 'call' AND f.agg = 1) > 0;
  DELETE FROM op WHERE d = (SELECT max(d) FROM op)
    AND (SELECT action FROM now) IN ('pop', 'close');
  INSERT INTO op
    SELECT coalesce((SELECT max(d) FROM op), 0) + 1,
      CASE now.action WHEN 'call' THEN now.key || '('
        WHEN 'unary' THEN CASE now.key WHEN '-' THEN 'neg' ELSE 'not' END
        WHEN 'list' THEN (SELECT state FROM sh) || '('
        ELSE now.key END,
      CASE now.action WHEN 'binary' THEN now.prec
        WHEN 'unary' THEN CASE now.key WHEN '-' THEN 12 ELSE 3 END ELSE 0 END
    FROM now WHERE now.action IN ('binary', 'unary', 'open', 'call', 'list');

  -- An expression is done: it is called what was typed.
  INSERT INTO unit
    SELECT sh.clause, sh.item, trim(substr(sh.line, sh.start, now.i - sh.start)), NULL
    FROM sh, now WHERE now.action = 'finish';
  INSERT INTO downward SELECT sh.item FROM sh, now
    WHERE now.action = 'finish' AND now.key = 'desc';
  UPDATE sh SET start = NULL, item = CASE
      WHEN clause = 'item' THEN item + 64
      WHEN clause IN ('value', 'set', 'order', 'key') THEN item + 1 ELSE 0 END
    WHERE (SELECT action FROM now) = 'finish';

  -- The rest of the statement.
  UPDATE sh SET verb = (SELECT key FROM now)
    WHERE (SELECT action FROM now) = 'verb';
  UPDATE sh SET tab = (SELECT key FROM now)
    WHERE (SELECT action FROM now) = 'tab';
  UPDATE sh SET verb = 'erase' WHERE (SELECT action FROM now) = 'erase';
  INSERT INTO source
    SELECT (SELECT count(*) FROM source), now.key, now.key,
      coalesce(sh.optional, 0), 0, NULL
    FROM now, sh WHERE now.action = 'source';
  UPDATE sh SET optional = CASE (SELECT action FROM now)
    WHEN 'optional' THEN 1 WHEN 'source' THEN 0 ELSE optional END;
  UPDATE source SET alias = (SELECT key FROM now)
    WHERE (SELECT action FROM now) = 'rename'
      AND i = (SELECT max(i) FROM source);
  UPDATE sh SET lim = (SELECT n FROM now)
    WHERE (SELECT action FROM now) = 'limit';
  UPDATE unit SET alias = 1, name = (SELECT text FROM now)
    WHERE (SELECT action FROM now) = 'alias'
      AND item = (SELECT item FROM sh) - 64;
  UPDATE sh SET item = tuple * 64, tuple = tuple + 1
    WHERE (SELECT action FROM now) = 'tuple';
  INSERT INTO names
    SELECT (SELECT count(*) FROM names), key, NULL FROM now
    WHERE action = 'column';

  -- On to the next token; a call has taken its parenthesis with it.
  UPDATE sh SET state = (SELECT next FROM now),
      clause = coalesce((SELECT clause FROM now), clause)
    WHERE (SELECT action FROM now) <> 'pop';
  UPDATE sh SET at = coalesce((SELECT min(i) FROM token WHERE i > (SELECT at FROM sh)), 1000)
    WHERE (SELECT action FROM now) <> 'pop';
  UPDATE sh SET at = (SELECT min(i) FROM token WHERE i > (SELECT at FROM sh)),
                state = 'operand'
    WHERE (SELECT action FROM now) = 'call';
  UPDATE sh SET item = 0 WHERE state = 'operand' AND clause IN ('where', 'having')
     OR (SELECT key FROM now) = 'by';
  UPDATE sh SET item = (SELECT count(*) FROM source) - 1
    WHERE state = 'operand' AND clause = 'on' AND (SELECT key FROM now) = 'on';
  UPDATE sh SET error = 'ON goes after a JOIN'
    WHERE clause = 'on' AND (SELECT count(*) FROM source) < 2;
  UPDATE sh SET mode = 'check' WHERE state = 'run';
  UPDATE sh SET mode = 'check', start = at WHERE state = 'body';
  UPDATE sh SET mode = 'done' WHERE state = 'nothing';
END;

-- Does all of it exist? And what is to be done, in what order.
CREATE TRIGGER check_names AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'check' BEGIN
  UPDATE sh SET mode = 'load';
  INSERT INTO source SELECT 0, tab, tab, 0, 0, NULL FROM sh
    WHERE verb IN ('update', 'delete');
  UPDATE source SET known = 1 FROM tab t WHERE t.name = source.tab;
  UPDATE sh SET error = 'no table called ' ||
      (SELECT tab FROM source WHERE known IS NULL ORDER BY i LIMIT 1)
    WHERE error IS NULL AND (SELECT count(*) FROM source WHERE known IS NULL) > 0;
  UPDATE sh SET error = 'no table called ' || tab
    WHERE error IS NULL AND verb IN ('insert', 'drop')
      AND (SELECT count(*) FROM tab t, sh s WHERE t.name = s.tab) = 0;
  UPDATE sh SET error = 'there is a table called ' || tab
    WHERE error IS NULL AND verb = 'create'
      AND (SELECT count(*) FROM tab t, sh s WHERE t.name = s.tab) > 0;
  UPDATE sh SET error = tab || ' is the kernel''s, and doesn''t let you do that'
    WHERE error IS NULL AND verb IN ('insert', 'update', 'delete', 'drop')
      AND (SELECT count(*) FROM tab t, sh s WHERE t.name = s.tab AND (
             t.kind = 'kernel' OR (t.kind = 'live' AND s.verb = 'drop'))) > 0;
  UPDATE sh SET error = 'a name can''t have a dot in it'
    WHERE error IS NULL AND verb IN ('create', 'program')
      AND (tab LIKE '%.%' OR
           (SELECT count(*) FROM names WHERE name LIKE '%.%') > 0);
  UPDATE sh SET error = 'eight tables at most'
    WHERE error IS NULL AND (SELECT count(*) FROM source) > 8;
  UPDATE sh SET error = 'eight things to group by at most'
    WHERE error IS NULL
      AND (SELECT count(*) FROM unit WHERE clause = 'key') > 8;
  UPDATE sh SET error = 'two tables are called the same: name one with AS'
    WHERE error IS NULL AND (SELECT count(*) FROM source a, source b
                             WHERE a.alias = b.alias AND a.i < b.i) > 0;
  UPDATE sh SET agg = 1
    WHERE (SELECT count(*) FROM unit WHERE clause IN ('key', 'having')) > 0;

  UPDATE names SET ok = 1 FROM col c
    WHERE c.tab = (SELECT tab FROM sh) AND c.name = names.name;
  INSERT INTO names SELECT c.i, c.name, 1 FROM col c, sh
    WHERE sh.verb = 'insert' AND c.tab = sh.tab
      AND (SELECT count(*) FROM names) = 0;

  -- Whose column each name is. ok is 1 then, 2 if it could be several's; a
  -- name with its table is only its own from here on, and has n = 1.
  INSERT INTO visible
    SELECT s.i, c.name, s.alias || '.' || c.name
    FROM sh JOIN source s ON sh.error IS NULL JOIN col c ON c.tab = s.tab;
  INSERT INTO hits
    SELECT p.clause, p.item, p.i
    FROM plan p JOIN visible v ON p.kind = 'col' AND (p.s = v.name OR p.s = v.whole)
    WHERE p.clause <> 'on' OR v.src <= p.item
    GROUP BY p.clause, p.item, p.i HAVING count(*) > 1;
  UPDATE plan SET ok = 1, src = v.src, s = v.name, n = 1 FROM visible v
    WHERE plan.kind = 'col' AND v.whole = plan.s
      AND (plan.clause <> 'on' OR v.src <= plan.item);
  UPDATE plan SET ok = 1, src = v.src FROM visible v
    WHERE plan.kind = 'col' AND plan.ok IS NULL AND v.name = plan.s
      AND (plan.clause <> 'on' OR v.src <= plan.item);
  UPDATE plan SET ok = 2 FROM hits h
    WHERE h.clause = plan.clause AND h.item = plan.item AND h.i = plan.i;

  -- `*` is every column.
  UPDATE sh SET error = '* stands alone, and needs a FROM'
    WHERE error IS NULL AND (
      (SELECT count(*) FROM plan WHERE kind = 'star') >
      (SELECT count(*) FROM plan p JOIN unit u
         ON u.name = '*' AND u.clause = p.clause AND u.item = p.item
       WHERE p.kind = 'star' AND p.clause = 'item')
      OR ((SELECT count(*) FROM source) = 0 AND
          (SELECT count(*) FROM plan WHERE kind = 'star') > 0));
  UPDATE sh SET error = '* is too many columns there'
    WHERE error IS NULL AND (SELECT count(*) FROM plan WHERE kind = 'star') > 0
      AND ((SELECT count(*) FROM plan WHERE kind = 'star') *
           (SELECT count(*) FROM visible) > 1000
        OR ((SELECT count(*) FROM visible) > 64 AND
            (SELECT count(*) FROM unit WHERE clause = 'item') > 1));
  INSERT INTO spread SELECT row_number() OVER (), src, name FROM visible;
  INSERT INTO unit
    SELECT 'item', p.item + v.i - 1, v.name, NULL
    FROM sh JOIN plan p ON p.kind = 'star' AND sh.error IS NULL
    JOIN spread v ON v.i > 0;
  DELETE FROM unit WHERE name = '*' AND alias IS NULL;
  INSERT INTO plan
    SELECT 1000 + v.i, 'item', p.item + v.i - 1, 'col', NULL, v.name, 0, 1, v.src
    FROM sh JOIN plan p ON p.kind = 'star' AND sh.error IS NULL
    JOIN spread v ON v.i > 0;
  DELETE FROM plan WHERE kind = 'star';

  -- After GROUP BY, HAVING and ORDER BY a column of the result can be meant,
  -- by its number if that is all there is, or by the name AS gave it. What
  -- that one is made of goes there instead.
  INSERT INTO ranked SELECT 0, item, lower(name), alias FROM unit
    WHERE clause = 'item' ORDER BY item;
  INSERT INTO ranked
    SELECT row_number() OVER (), item, name, alias FROM ranked;
  DELETE FROM ranked WHERE pos = 0;
  UPDATE plan SET i = i * 4096 WHERE clause IN ('order', 'key', 'having');
  INSERT INTO alone SELECT clause, item, min(i) FROM plan
    WHERE clause IN ('order', 'key') GROUP BY clause, item HAVING count(*) = 1;
  INSERT INTO meant
    SELECT p.clause, p.item, p.i, p.inside, r.item
    FROM alone a JOIN plan p ON p.clause = a.clause AND p.item = a.item
    JOIN ranked r ON r.pos = p.n
    WHERE p.kind = 'push';
  UPDATE sh SET error = 'there is no column with that number'
    WHERE error IS NULL AND (SELECT count(*) FROM meant) <> (
      SELECT count(*) FROM alone a
      JOIN plan p ON p.clause = a.clause AND p.item = a.item
      WHERE p.kind = 'push' AND p.n IS NOT NULL);
  INSERT INTO meant
    SELECT p.clause, p.item, p.i, p.inside, min(r.item)
    FROM plan p JOIN ranked r ON r.name = p.s AND r.alias = 1
    WHERE p.kind = 'col' AND p.clause IN ('order', 'key', 'having')
      AND coalesce(p.ok, 0) <> 1
    GROUP BY p.clause, p.item, p.i, p.inside;
  INSERT INTO meant
    SELECT p.clause, p.item, p.i, p.inside, min(r.item)
    FROM alone a JOIN plan p ON p.clause = a.clause AND p.item = a.item
    JOIN ranked r ON r.name = p.s AND r.alias = 1
    WHERE p.kind = 'col' AND p.clause = 'order' AND p.ok = 1 AND p.n IS NULL
    GROUP BY p.clause, p.item, p.i, p.inside;
  UPDATE sh SET error = 'that is too much for one statement'
    WHERE error IS NULL AND (SELECT count(*) FROM plan) + (
      SELECT count(*) FROM meant m
      JOIN plan q ON q.clause = 'item' AND q.item = m.target) > 4000;
  UPDATE plan SET kind = 'gone' FROM meant m
    WHERE m.clause = plan.clause AND m.item = plan.item AND m.i = plan.i;
  INSERT INTO plan
    SELECT m.i + q.i, m.clause, m.item, q.kind, q.n, q.s, q.inside + m.inside,
           q.ok, q.src
    FROM sh JOIN meant m ON sh.error IS NULL
    JOIN plan q ON q.clause = 'item' AND q.item = m.target;
  DELETE FROM plan WHERE kind = 'gone';

  UPDATE sh SET error = 'no column called ' ||
      (SELECT min(s) FROM plan WHERE kind = 'col' AND ok IS NULL)
    WHERE error IS NULL
      AND (SELECT count(*) FROM plan WHERE kind = 'col' AND ok IS NULL) > 0;
  UPDATE sh SET error = (SELECT min(s) FROM plan WHERE kind = 'col' AND ok = 2) ||
      ' is in more than one table: say whose'
    WHERE error IS NULL
      AND (SELECT count(*) FROM plan WHERE kind = 'col' AND ok = 2) > 0;
  UPDATE sh SET error = 'no column called ' ||
      (SELECT min(name) FROM names WHERE ok IS NULL)
    WHERE error IS NULL AND verb IN ('insert', 'update')
      AND (SELECT count(*) FROM names WHERE ok IS NULL) > 0;
  UPDATE sh SET error = 'a column is named twice'
    WHERE error IS NULL AND (SELECT count(*) FROM names a, names b
                             WHERE a.name = b.name AND a.i < b.i) > 0;
  UPDATE sh SET error = 'as many values as columns, please: ' ||
      CAST((SELECT count(*) FROM names) AS TEXT)
    WHERE error IS NULL AND verb = 'insert' AND (
      (SELECT count(*) FROM unit) <> tuple * (SELECT count(*) FROM names) OR
      (SELECT max(item % 64) FROM unit) >= (SELECT count(*) FROM names));
  UPDATE sh SET error =
      'count, sum, min and max go after SELECT, HAVING or ORDER BY, and not in each other'
    WHERE error IS NULL AND (
      SELECT count(*) FROM plan JOIN function f ON f.name = plan.s
      WHERE plan.kind = 'call' AND f.agg = 1
        AND (plan.clause NOT IN ('item', 'having', 'order')
             OR plan.inside > 1)) > 0;

  -- Of a group there is what it is grouped by, and what is made of all its
  -- rows. (A part of) an expression is what it is grouped by if it has the same
  -- code, as in postfix a part is what stands together.
  INSERT INTO draft
    SELECT p.clause, p.item, p.i, p.kind || ' ' || coalesce(p.s, '') || ' ' ||
      CASE WHEN p.kind = 'col' OR p.n IS NULL THEN '' ELSE CAST(p.n AS TEXT) END ||
      ' ' || coalesce(CAST(p.src AS TEXT), '')
    FROM sh JOIN plan p ON sh.agg = 1 AND sh.error IS NULL
    WHERE p.clause IN ('item', 'having', 'order', 'key')
    ORDER BY p.clause, p.item, p.i;
  UPDATE sh SET error = 'that is too much for one statement'
    WHERE error IS NULL AND (SELECT count(*) FROM draft) > 400;
  DELETE FROM draft WHERE (SELECT error FROM sh) IS NOT NULL;
  INSERT INTO coded
    SELECT row_number() OVER (), clause, item, i, what FROM draft;
  INSERT INTO span SELECT clause, item, min(seq), count(*) FROM coded
    GROUP BY clause, item;
  INSERT INTO same
    SELECT y.seq - (x.seq - k.first), k.size
    FROM span k
    JOIN coded x ON x.clause = k.clause AND x.item = k.item
    JOIN coded y ON y.what = x.what
    WHERE k.clause = 'key' AND k.size > 1 AND y.clause <> 'key'
    GROUP BY y.clause, y.item, k.item, k.size, y.seq - (x.seq - k.first)
    HAVING count(*) = k.size;
  INSERT INTO covered
    SELECT c.clause, c.item, c.i FROM same m
    JOIN coded c ON c.seq >= m.first AND c.seq < m.first + m.size;
  INSERT INTO keycol
    SELECT p.src, p.s FROM span k
    JOIN plan p ON p.clause = k.clause AND p.item = k.item
    WHERE k.clause = 'key' AND k.size = 1 AND p.kind = 'col';
  UPDATE plan SET ok = 3 FROM covered c
    WHERE c.clause = plan.clause AND c.item = plan.item AND c.i = plan.i;
  UPDATE plan SET ok = 3 FROM keycol k
    WHERE plan.kind = 'col' AND k.src = plan.src AND k.name = plan.s;
  UPDATE sh SET error = (
      SELECT min(s) FROM plan WHERE kind = 'col' AND ok = 1 AND inside = 0
        AND clause IN ('item', 'having', 'order')) ||
      ' has to be in GROUP BY, or in a count, sum, min or max'
    WHERE error IS NULL AND agg = 1 AND (
      SELECT count(*) FROM plan WHERE kind = 'col' AND ok = 1 AND inside = 0
        AND clause IN ('item', 'having', 'order')) > 0;

  -- What tables can be joined by: a column that has to equal one of a table
  -- before it, but not by another table's ON.
  INSERT INTO linked
    SELECT row_number() OVER (),
      CASE WHEN a.src > b.src THEN a.src ELSE b.src END,
      CASE WHEN a.src > b.src THEN a.s ELSE b.s END,
      CASE WHEN a.src > b.src THEN b.src ELSE a.src END,
      CASE WHEN a.src > b.src THEN b.s ELSE a.s END
    FROM equal e
    JOIN plan a ON a.clause = e.clause AND a.item = e.item AND a.i = e.i - 2
    JOIN plan b ON b.clause = e.clause AND b.item = e.item AND b.i = e.i - 1
    WHERE a.kind = 'col' AND b.kind = 'col' AND a.src <> b.src
      AND (e.clause = 'where' OR e.item = a.src OR e.item = b.src);

  -- The rows: table after table, each with its ON, then WHERE, the groups and
  -- HAVING. Then their order, and at last their values.
  INSERT INTO work SELECT i * 10, 'join', i FROM source WHERE i > 0;
  INSERT INTO work SELECT i * 10 + 1, 'on', i FROM source WHERE i > 0;
  INSERT INTO work SELECT 1000, clause, item FROM unit WHERE clause = 'where';
  INSERT INTO work SELECT 1100 + item, clause, item FROM unit WHERE clause = 'key';
  INSERT INTO work SELECT 2000, 'group', 0 FROM sh WHERE agg = 1;
  INSERT INTO work SELECT 2100, clause, item FROM unit WHERE clause = 'having';
  INSERT INTO work SELECT 3000 + item, clause, item FROM unit WHERE clause = 'order';
  UPDATE sh SET keys = (SELECT count(*) FROM unit WHERE clause = 'order');
  INSERT INTO work SELECT 10000 + item, clause, item FROM unit
    WHERE clause IN ('item', 'set', 'value');
END;

-- The tables, as cells: one a step, and of each only the columns that are used.
CREATE TRIGGER load AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'load' BEGIN
  DELETE FROM want;
  INSERT INTO want SELECT i, tab, 0, 0 FROM source
    WHERE i = (SELECT min(i) FROM source WHERE loaded = 0);
  UPDATE source SET loaded = 1 FROM want WHERE want.src = source.i;
  UPDATE want SET width = (SELECT count(*) FROM col c JOIN want w ON c.tab = w.tab);
  UPDATE want SET size = CASE tab
    WHEN 'tables' THEN (SELECT count(*) FROM tab)
    WHEN 'columns' THEN (SELECT count(*) FROM col)
    WHEN 'process' THEN (SELECT count(*) FROM process)
    WHEN 'program' THEN (SELECT count(*) FROM program)
    WHEN 'script' THEN (SELECT count(*) FROM script)
    WHEN 'frame' THEN (SELECT count(*) FROM frame)
    WHEN 'memory_map' THEN (SELECT count(*) FROM memory_map)
    WHEN 'grammar' THEN (SELECT count(*) FROM rule)
    WHEN 'history' THEN (SELECT count(*) FROM history)
    ELSE (SELECT count(*) FROM stored s JOIN want w ON s.tab = w.tab) / width END;
  UPDATE sh SET error = 'those tables are too big to have at once'
    WHERE (SELECT count(*) FROM cell) + (SELECT size * width FROM want) > 4000
       OR (SELECT count(*) FROM srcrow) + (SELECT size FROM want) > 4000;
  DELETE FROM want WHERE (SELECT error FROM sh) IS NOT NULL;

  INSERT INTO cell (src, row, col, n, s) SELECT w.src, s.row, s.col, s.n, s.s
    FROM want w JOIN stored s ON s.tab = w.tab;

  INSERT INTO cell (src, row, col, n, s) SELECT w.src, t.id, 'name', NULL, t.name FROM tab t, want w WHERE w.tab = 'tables';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, t.id, 'kind', NULL, t.kind FROM tab t, want w WHERE w.tab = 'tables';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, t.id * 100 + c.i, 'tab', NULL, c.tab FROM tab t, col c, want w WHERE w.tab = 'columns' AND c.tab = t.name;
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, t.id * 100 + c.i, 'i', c.i, NULL FROM tab t, col c, want w WHERE w.tab = 'columns' AND c.tab = t.name;
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, t.id * 100 + c.i, 'name', NULL, c.name FROM tab t, col c, want w WHERE w.tab = 'columns' AND c.tab = t.name;
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.pid + 1, 'pid', p.pid, NULL FROM process p, want w WHERE w.tab = 'process';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.pid + 1, 'name', NULL, p.name FROM process p, want w WHERE w.tab = 'process';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.pid + 1, 'state', NULL, CASE WHEN p.pid = (SELECT pid FROM current) THEN 'RUNNING' ELSE p.state END FROM process p, want w WHERE w.tab = 'process';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.pid + 1, 'weight', p.weight, NULL FROM process p, want w WHERE w.tab = 'process';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.pid + 1, 'ticks', p.ticks, NULL FROM process p, want w WHERE w.tab = 'process';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.pid + 1, 'share', p.share, NULL FROM process p, want w WHERE w.tab = 'process';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.pid + 1, 'vruntime', p.vruntime, NULL FROM process p, want w WHERE w.tab = 'process';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.pid + 1, 'rip', p.rip, NULL FROM process p, want w WHERE w.tab = 'process';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.pid + 1, 'cr3', p.cr3, NULL FROM process p, want w WHERE w.tab = 'process';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.scancode + 1, 'name', NULL, p.name FROM program p, want w WHERE w.tab = 'program';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.scancode + 1, 'weight', p.weight, NULL FROM program p, want w WHERE w.tab = 'program';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, f.address, 'address', f.address, NULL FROM frame f, want w WHERE w.tab = 'frame';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, f.address, 'pid', f.pid, NULL FROM frame f, want w WHERE w.tab = 'frame';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, f.address, 'part', NULL, f.part FROM frame f, want w WHERE w.tab = 'frame';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, m.base + 1, 'base', m.base, NULL FROM memory_map m, want w WHERE w.tab = 'memory_map';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, m.base + 1, 'length', m.length, NULL FROM memory_map m, want w WHERE w.tab = 'memory_map';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, m.base + 1, 'type', NULL, m.type FROM memory_map m, want w WHERE w.tab = 'memory_map';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, 1, 'bootloader', NULL, b.bootloader FROM boot_info b, want w WHERE w.tab = 'boot_info';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, 1, 'version', NULL, b.bootloader_version FROM boot_info b, want w WHERE w.tab = 'boot_info';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, 1, 'firmware', NULL, b.firmware FROM boot_info b, want w WHERE w.tab = 'boot_info';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, 1, 'width', b.framebuffer_width, NULL FROM boot_info b, want w WHERE w.tab = 'boot_info';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, 1, 'height', b.framebuffer_height, NULL FROM boot_info b, want w WHERE w.tab = 'boot_info';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, 1, 'cr3', b.cr3, NULL FROM boot_info b, want w WHERE w.tab = 'boot_info';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, 1, 'tick', c.tick, NULL FROM clock c, want w WHERE w.tab = 'clock';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, 1, 'booted', b.boot_time, NULL FROM boot_info b, want w WHERE w.tab = 'clock';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, r.id, 'state', NULL, r.state FROM rule r, want w WHERE w.tab = 'grammar';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, r.id, 'token', NULL, r.key FROM rule r, want w WHERE w.tab = 'grammar';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, r.id, 'action', NULL, r.action FROM rule r, want w WHERE w.tab = 'grammar';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, r.id, 'next', NULL, r.next FROM rule r, want w WHERE w.tab = 'grammar';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, h.id, 'id', h.id, NULL FROM history h, want w WHERE w.tab = 'history';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, h.id, 'text', NULL, h.text FROM history h, want w WHERE w.tab = 'history';
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, 1, 'sectors', d.sectors, NULL FROM disk d, want w WHERE w.tab = 'disk' AND d.present = 1;
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, 1, 'statements', CASE d.ready WHEN 1 THEN d.seq END, NULL FROM disk d, want w WHERE w.tab = 'disk' AND d.present = 1;
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, 1, 'made', CASE d.ready WHEN 1 THEN d.made END, NULL FROM disk d, want w WHERE w.tab = 'disk' AND d.present = 1;
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.scancode * 100 + c.i, 'program', NULL, c.program FROM script c, program p, want w WHERE w.tab = 'script' AND p.name = c.program;
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.scancode * 100 + c.i, 'i', c.i, NULL FROM script c, program p, want w WHERE w.tab = 'script' AND p.name = c.program;
  INSERT INTO cell (src, row, col, n, s) SELECT w.src, p.scancode * 100 + c.i, 'statement', NULL, c.text FROM script c, program p, want w WHERE w.tab = 'script' AND p.name = c.program;

  INSERT INTO srcrow
    SELECT cell.src, cell.row
    FROM want w JOIN col c ON c.tab = w.tab AND c.i = 0
    JOIN cell ON cell.src = w.src AND cell.col = c.name;
  UPDATE cell SET live = 1 FROM plan p
    WHERE p.kind = 'col' AND p.src = cell.src AND p.s = cell.col;
  DELETE FROM cell WHERE live IS NULL;

  -- The first table's rows are where it begins, or one row of nothing.
  INSERT INTO rowset SELECT row, NULL, 0 FROM srcrow
    WHERE (SELECT src FROM want) = 0;
  INSERT INTO member SELECT row, 0, row, NULL FROM srcrow
    WHERE (SELECT src FROM want) = 0;
  INSERT INTO rowset SELECT 1, NULL, 0 FROM sh
    WHERE (SELECT count(*) FROM source) = 0;
  UPDATE sh SET mode = 'eval'
    WHERE (SELECT count(*) FROM source WHERE loaded = 0) = 0;
END;

-- One instruction, on all rows.
CREATE TRIGGER eval AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'eval' BEGIN
  UPDATE sh SET mode = 'finish' WHERE (SELECT count(*) FROM work) = 0;
  UPDATE sh SET unit = w.id, clause = w.clause, item = w.item, pc = 0, d = 0
    FROM work w WHERE sh.unit IS NULL AND w.id = (SELECT min(id) FROM work);
  DELETE FROM ins;
  INSERT INTO ins SELECT p.i, p.kind, p.n, p.s, p.src FROM plan p, sh
    WHERE p.clause = sh.clause AND p.item = sh.item AND p.i > sh.pc
    ORDER BY p.i LIMIT 1;
  UPDATE sh SET pc = ins.i FROM ins;
  UPDATE sh SET error = 'that is too much at once: try a WHERE'
    WHERE (SELECT count(*) FROM stack) + (SELECT count(*) FROM rowset) > 4000;

  -- Text that is made in a step has to fit in what there is for it, too. A
  -- join can have one text many times.
  UPDATE sh SET error = 'that is too much text at once'
    WHERE (SELECT sum(length(s)) FROM stack) > 50000
       OR (SELECT sum(length(s)) FROM result) > 100000
       OR (SELECT sum(length(s)) FROM sorted) > 100000
       OR (SELECT sum(length(c.s)) FROM ins
           JOIN member m ON ins.kind = 'col' AND m.src = ins.src
           JOIN cell c ON c.src = m.src AND c.row = m.base AND c.col = ins.s) > 200000;

  INSERT INTO stack SELECT r.row, sh.d + 1, ins.n, ins.s
    FROM ins, sh, rowset r WHERE ins.kind = 'push' AND sh.error IS NULL;
  INSERT INTO stack SELECT r.row, sh.d + 1, c.n, c.s
    FROM ins JOIN sh ON ins.kind = 'col' AND sh.error IS NULL
    JOIN rowset r ON r.row IS NOT NULL
    JOIN member m ON m.row = r.row AND m.src = ins.src
    JOIN cell c ON c.row = m.base AND c.src = ins.src AND c.col = ins.s;
  INSERT INTO stack SELECT r.row, sh.d + 1, NULL, NULL
    FROM ins JOIN sh ON ins.kind = 'col' AND sh.error IS NULL
    JOIN rowset r ON r.row IS NOT NULL
    JOIN member m ON m.row = r.row AND m.src = ins.src
    WHERE m.base IS NULL;
  UPDATE sh SET d = d + 1 WHERE (SELECT kind FROM ins) IN ('push', 'col');

  -- a and b are what is on top, b the later one.
  DELETE FROM tmp;
  INSERT INTO tmp
    SELECT a.row,
      CASE ins.s
        WHEN '+' THEN a.n + b.n
        WHEN '-' THEN a.n - b.n
        WHEN '*' THEN a.n * b.n
        WHEN '/' THEN CASE WHEN b.n <> 0 THEN a.n / b.n END
        WHEN '%' THEN CASE WHEN b.n <> 0 THEN a.n % b.n END
        WHEN '^' THEN CASE WHEN b.n BETWEEN 0 AND 64 THEN
            CASE WHEN a.n ^ b.n BETWEEN -9000000000000000000 AND 9000000000000000000
                 THEN CAST(a.n ^ b.n AS INT) END END
        WHEN 'and' THEN CASE WHEN a.n = 0 OR b.n = 0 THEN 0
                             WHEN a.n <> 0 AND b.n <> 0 THEN 1 END
        WHEN 'or' THEN CASE WHEN a.n <> 0 OR b.n <> 0 THEN 1
                            WHEN a.n = 0 AND b.n = 0 THEN 0 END
        WHEN '||' THEN NULL
        WHEN 'in' THEN b.n
        WHEN 'not in' THEN CASE b.n WHEN 0 THEN 1 WHEN 1 THEN 0 END
        ELSE CASE
          WHEN (a.n IS NULL AND a.s IS NULL) OR (b.n IS NULL AND b.s IS NULL)
            THEN NULL
          WHEN CASE ins.s
            WHEN '=' THEN a.n = b.n OR a.s = b.s
            WHEN '<' THEN a.n < b.n OR a.s < b.s
            WHEN '<=' THEN a.n <= b.n OR a.s <= b.s
            WHEN '>' THEN a.n > b.n OR a.s > b.s
            WHEN '>=' THEN a.n >= b.n OR a.s >= b.s
            WHEN 'like' THEN a.s LIKE b.s
            WHEN 'not like' THEN NOT (a.s LIKE b.s)
            ELSE coalesce(NOT (a.n = b.n OR a.s = b.s), 1 = 1) END THEN 1
          ELSE 0 END
      END,
      CASE ins.s WHEN '||' THEN coalesce(a.s, CAST(a.n AS TEXT)) ||
                                coalesce(b.s, CAST(b.n AS TEXT)) END
    FROM ins JOIN sh ON ins.kind = 'op' AND ins.s IN (
        '+', '-', '*', '/', '%', '^', 'and', 'or', '||', '=', '<', '<=', '>',
        '>=', '<>', '!=', 'like', 'not like', 'in', 'not in')
      AND sh.error IS NULL
    JOIN stack b ON b.d = sh.d
    JOIN stack a ON a.d = sh.d - 1 AND a.row = b.row;
  -- One operand.
  INSERT INTO tmp
    SELECT a.row,
      CASE ins.s
        WHEN 'neg' THEN 0 - a.n
        WHEN 'abs' THEN abs(a.n)
        WHEN 'not' THEN CASE WHEN a.n = 0 THEN 1 WHEN a.n <> 0 THEN 0 END
        WHEN 'is null' THEN CASE WHEN a.n IS NULL AND a.s IS NULL THEN 1 ELSE 0 END
        WHEN 'is not null' THEN CASE WHEN a.n IS NULL AND a.s IS NULL THEN 0 ELSE 1 END
        WHEN 'length' THEN length(coalesce(a.s, CAST(a.n AS TEXT))) END,
      CASE ins.s WHEN 'upper' THEN upper(a.s) WHEN 'lower' THEN lower(a.s) END
    FROM ins JOIN sh ON ins.s IN ('neg', 'abs', 'not', 'is null',
        'is not null', 'length', 'upper', 'lower') AND ins.kind IN ('op', 'call')
    JOIN stack a ON a.d = sh.d;
  -- x is sought, b is whether it was among those before, a is the next one.
  INSERT INTO tmp
    SELECT a.row,
      CASE WHEN b.n = 1 OR x.n = a.n OR x.s = a.s THEN 1
           WHEN b.n IS NULL OR (x.n IS NULL AND x.s IS NULL)
             OR (a.n IS NULL AND a.s IS NULL) THEN NULL
           ELSE 0 END, NULL
    FROM ins JOIN sh ON ins.kind = 'op' AND ins.s = 'among' AND sh.error IS NULL
    JOIN stack a ON a.d = sh.d
    JOIN stack b ON b.d = sh.d - 1 AND b.row = a.row
    JOIN stack x ON x.d = sh.d - 2 AND x.row = a.row;
  -- The operands of a group's rows, for the group's. Without GROUP BY there is
  -- one, row 0, even if there are no rows.
  DELETE FROM total;
  INSERT INTO total
    SELECT r.grp,
      CASE (SELECT s FROM ins) WHEN 'count' THEN count(a.n) + count(a.s)
        WHEN 'sum' THEN sum(a.n) WHEN 'min' THEN min(a.n) ELSE max(a.n) END,
      CASE (SELECT s FROM ins) WHEN 'min' THEN min(a.s)
        WHEN 'max' THEN max(a.s) END
    FROM ins JOIN function f ON f.name = ins.s AND f.agg = 1 AND ins.kind = 'call'
    JOIN sh ON sh.error IS NULL
    JOIN stack a ON a.d = sh.d JOIN rowset r ON r.row = a.row
    WHERE r.row > 0 GROUP BY r.grp;
  INSERT INTO total
    SELECT 0, CASE ins.s WHEN 'count' THEN 0 END, NULL
    FROM ins JOIN function f ON f.name = ins.s AND f.agg = 1 AND ins.kind = 'call'
    WHERE (SELECT count(*) FROM total) = 0;
  INSERT INTO tmp SELECT t.row, t.n, t.s
    FROM total t JOIN rowset r ON r.row = t.row;

  UPDATE sh SET d = d - 1 WHERE (SELECT kind FROM ins) = 'op'
    AND (SELECT s FROM ins) NOT IN ('neg', 'not', 'is null', 'is not null');
  DELETE FROM stack WHERE d >= (SELECT d FROM sh)
    AND (SELECT kind FROM ins) IN ('op', 'call');
  INSERT INTO stack SELECT t.row, sh.d, t.n, t.s FROM tmp t, sh, ins
    WHERE ins.kind IN ('op', 'call');
END;

-- The next table joins: its rows with those there are, all of them, or only
-- those that are equal where they have to be. ON sees to the rest.
CREATE TRIGGER join_table AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'eval' AND (SELECT clause FROM sh) = 'join'
 AND (SELECT count(*) FROM work) > 0 BEGIN
  DELETE FROM pair; DELETE FROM prior; DELETE FROM former;
  INSERT INTO prior SELECT row, NULL FROM rowset;
  INSERT INTO former SELECT row, src, base FROM member;
  DELETE FROM linked WHERE src < (SELECT item FROM sh);

  UPDATE sh SET error = 'that is too much at once: join by something that is equal'
    WHERE (SELECT count(*) FROM linked WHERE src = (SELECT item FROM sh)) = 0
      AND (SELECT count(*) FROM rowset) *
          (SELECT count(*) FROM srcrow WHERE src = (SELECT item FROM sh)) > 4000;
  INSERT INTO pair
    SELECT row_number() OVER (), r.row, b.row
    FROM sh JOIN rowset r ON sh.error IS NULL JOIN srcrow b ON b.src = sh.item
    WHERE (SELECT count(*) FROM linked WHERE src = (SELECT item FROM sh)) = 0;

  -- One equation is enough. Numbers first, and then texts.
  DELETE FROM linked WHERE src = (SELECT item FROM sh) AND nr > (
    SELECT min(nr) FROM linked WHERE src = (SELECT item FROM sh));
  INSERT INTO pair
    SELECT row_number() OVER (), m.row, c.row
    FROM sh JOIN linked l ON l.src = sh.item
    JOIN member m ON m.src = l.other
    JOIN cell o ON o.row = m.base AND o.src = l.other AND o.col = l.othercol
    JOIN cell c ON c.n = o.n AND c.src = l.src AND c.col = l.col
    LIMIT 4001;
  INSERT INTO pair
    SELECT row_number() OVER () + (SELECT count(*) FROM pair), m.row, c.row
    FROM sh JOIN linked l ON l.src = sh.item
    JOIN member m ON m.src = l.other
    JOIN cell o ON o.row = m.base AND o.src = l.other AND o.col = l.othercol
    JOIN cell c ON c.s = o.s AND c.src = l.src AND c.col = l.col
    LIMIT 4001 - (SELECT count(*) FROM pair);
  UPDATE sh SET error = 'that is too much at once: that join has too many rows'
    WHERE (SELECT count(*) FROM pair) * (item + 1) > 4000;

  DELETE FROM rowset; DELETE FROM member;
  INSERT INTO rowset SELECT p.row, NULL, 0 FROM sh JOIN pair p ON sh.error IS NULL;
  INSERT INTO member SELECT p.row, f.src, f.base, NULL
    FROM sh JOIN pair p ON sh.error IS NULL JOIN former f ON f.row = p.old;
  INSERT INTO member SELECT p.row, sh.item, p.base, NULL
    FROM sh JOIN pair p ON sh.error IS NULL;
END;

-- WHERE, ON and HAVING: only rows they are true for stay.
CREATE TRIGGER filter AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'eval' AND (SELECT count(*) FROM ins) = 0
 AND (SELECT clause FROM sh) IN ('where', 'on', 'having')
 AND (SELECT count(*) FROM work) > 0 BEGIN
  UPDATE rowset SET keep = 1 FROM stack
    WHERE stack.row = rowset.row AND stack.n <> 0;
  UPDATE rowset SET keep = 1 WHERE row > 0 AND (SELECT clause FROM sh) = 'having';
  UPDATE rowset SET keep = 1
    WHERE (SELECT count(*) FROM unit u, sh
           WHERE u.clause = sh.clause AND u.item = sh.item) = 0;
  DELETE FROM rowset WHERE keep IS NULL;
  UPDATE rowset SET keep = NULL;
  UPDATE member SET live = 1 FROM rowset r WHERE r.row = member.row;
  DELETE FROM member WHERE live IS NULL;
  UPDATE member SET live = NULL;

  -- LEFT JOIN: who found nobody is there alone.
  DELETE FROM tmp;
  INSERT INTO tmp SELECT p.old, NULL, NULL
    FROM pair p JOIN rowset r ON r.row = p.row
    WHERE (SELECT clause FROM sh) = 'on';
  UPDATE prior SET hit = 1 FROM tmp WHERE tmp.row = prior.row;
  DELETE FROM tmp;
  INSERT INTO tmp
    SELECT 5000 + row_number() OVER (), p.row, NULL
    FROM sh JOIN source s ON sh.clause = 'on' AND s.i = sh.item AND s.optional = 1
    JOIN prior p ON p.hit IS NULL;
  UPDATE sh SET error = 'that is too much at once: that join has too many rows'
    WHERE ((SELECT count(*) FROM rowset) + (SELECT count(*) FROM tmp)) * (item + 1) > 4000
      AND clause = 'on';
  DELETE FROM tmp WHERE (SELECT error FROM sh) IS NOT NULL;
  INSERT INTO rowset SELECT row, NULL, 0 FROM tmp;
  INSERT INTO member SELECT t.row, f.src, f.base, NULL
    FROM tmp t JOIN former f ON f.row = t.n;
  INSERT INTO member SELECT t.row, sh.item, NULL, NULL FROM tmp t, sh;
  DELETE FROM tmp;
END;

-- GROUP BY: a group is told by the first row it has. For each thing to group
-- by, the groups there are fall apart into those that agree on that as well.
CREATE TRIGGER group_by AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'eval' AND (SELECT count(*) FROM ins) = 0
 AND (SELECT clause FROM sh) = 'key' BEGIN
  DELETE FROM sorted_out; DELETE FROM bucket; DELETE FROM tmp;
  INSERT INTO sorted_out
    SELECT r.row, r.grp, CASE WHEN a.s IS NOT NULL THEN 's' || a.s
                              WHEN a.n IS NOT NULL THEN CAST(a.n AS TEXT)
                              ELSE '' END
    FROM rowset r JOIN stack a ON a.row = r.row;
  INSERT INTO bucket SELECT old, key, min(row) FROM sorted_out GROUP BY old, key;
  INSERT INTO tmp SELECT o.row, b.rep, NULL
    FROM sorted_out o JOIN bucket b ON b.old = o.old AND b.key = o.key;
  UPDATE rowset SET grp = tmp.n FROM tmp WHERE tmp.row = rowset.row;
  DELETE FROM sorted_out; DELETE FROM bucket;
END;

-- And then each gets its row.
CREATE TRIGGER make_groups AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'eval' AND (SELECT clause FROM sh) = 'group'
 AND (SELECT count(*) FROM work) > 0 BEGIN
  DELETE FROM tmp;
  INSERT INTO tmp SELECT row, row_number() OVER () - 5000, NULL FROM rowset
    WHERE row = grp;
  UPDATE sh SET error = 'that is too much at once: try a WHERE'
    WHERE (SELECT count(*) FROM rowset) + (SELECT count(*) FROM tmp) > 4000
       OR (SELECT count(*) FROM member) + (SELECT count(*) FROM tmp) *
          (SELECT count(*) FROM source) > 4000;
  DELETE FROM tmp WHERE (SELECT error FROM sh) IS NOT NULL;
  UPDATE rowset SET grp = tmp.n FROM tmp WHERE tmp.row = rowset.grp;
  INSERT INTO member SELECT t.n, m.src, m.base, NULL
    FROM tmp t JOIN member m ON m.row = t.row;
  INSERT INTO rowset SELECT n, NULL, NULL FROM tmp;
  INSERT INTO rowset SELECT 0, NULL, NULL FROM sh
    WHERE (SELECT count(*) FROM unit WHERE clause = 'key') = 0;
END;

-- An expression is evaluated: every row has one value on its stack.
CREATE TRIGGER consume AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'eval' AND (SELECT count(*) FROM ins) = 0
 AND (SELECT count(*) FROM work) > 0 BEGIN
  INSERT INTO sorted SELECT stack.row, sh.item, stack.n, stack.s FROM stack, sh
    WHERE sh.clause = 'order' AND (sh.agg = 0 OR stack.row <= 0)
      AND (SELECT count(*) FROM sorted) + (SELECT count(*) FROM stack) <= 4000;

  UPDATE sh SET error = 'that is too much at once: fewer columns, or a WHERE'
    WHERE (SELECT count(*) FROM result) + (SELECT count(*) FROM rowset) > 4000
       OR (SELECT count(*) FROM sorted) + (SELECT count(*) FROM rowset) > 4000;
  INSERT INTO result SELECT stack.row, sh.item, NULL, stack.n, stack.s
    FROM stack, sh WHERE sh.clause IN ('item', 'set', 'value')
      AND sh.error IS NULL AND (sh.agg = 0 OR stack.row <= 0);
  INSERT INTO head SELECT sh.item, u.name, sh.x, length(u.name)
    FROM sh JOIN unit u ON u.clause = sh.clause AND u.item = sh.item
    WHERE sh.clause = 'item';
  UPDATE head SET width = (
      SELECT max(length(coalesce(s, CAST(n AS TEXT), 'null'))) FROM result
      WHERE item = (SELECT item FROM sh))
    WHERE item = (SELECT item FROM sh) AND width < (
      SELECT max(length(coalesce(s, CAST(n AS TEXT), 'null'))) FROM result
      WHERE item = (SELECT item FROM sh));
  UPDATE sh SET x = head.x + head.width + 2 FROM head
    WHERE sh.clause = 'item' AND head.item = sh.item;
  DELETE FROM stack;
  DELETE FROM work WHERE id = (SELECT unit FROM sh);
  UPDATE sh SET unit = NULL;
END;

-- ---------------------------------------------------------------- finish ---

CREATE TABLE help (i INT, text TEXT);
INSERT INTO help VALUES
  (0, 'SELECT things FROM table JOIN table ON ... WHERE ... GROUP BY ... HAVING ...'),
  (1, '       ORDER BY ... LIMIT n'),
  (2, 'INSERT INTO table (columns) VALUES (...), (...)'),
  (3, 'UPDATE table SET column = ..., ... WHERE ...'),
  (4, 'DELETE FROM table WHERE ...'),
  (5, 'CREATE TABLE table (columns)     DROP TABLE table     CLEAR'),
  (6, 'CREATE PROGRAM name AS statement; statement; ...     DROP PROGRAM name'),
  (7, '       in which SLEEP milliseconds and REPEAT, or REPEAT times, are ones too'),
  (8, ''),
  (9, 'SELECT * FROM tables                          what there is'),
  (10, 'SELECT * FROM process                         what is running'),
  (11, 'INSERT INTO process (name) VALUES (''HARE'')    start a program'),
  (12, 'UPDATE process SET weight = 9 WHERE pid = 2   give it more of the CPU'),
  (13, 'DELETE FROM process WHERE pid = 2             kill it'),
  (14, 'CREATE DATABASE                               keep tables on the disk');

CREATE TRIGGER finish AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'finish' BEGIN
  -- select: the names, and then `print`.
  UPDATE sh SET pc = -1, mode = CASE verb WHEN 'select' THEN 'print' ELSE 'done' END;
  DELETE FROM picked;
  DELETE FROM rowset WHERE row > 0 AND (SELECT agg FROM sh) = 1;
  -- (Who says it, if it wasn't asked for here.)
  INSERT INTO out SELECT 0, 0, lower(p.name) || ' (' || CAST(p.pid AS TEXT) || ') says', 5308240
    FROM sh JOIN process p ON p.pid = sh.pid WHERE sh.verb = 'select';
  INSERT INTO out SELECT sh.quiet / 2, h.x, h.name, 8421504 FROM head h, sh;
  INSERT INTO out
    SELECT sh.quiet / 2 + 1, h.x, substr('----------------------------------------------------------------------------------------------------', 1, h.width), 4210752
    FROM head h, sh;

  -- Which column each value is for: the names are in the order of the values.
  UPDATE result SET col = names.name FROM names
    WHERE names.i = CASE (SELECT verb FROM sh) WHEN 'insert' THEN result.item % 64
                    ELSE result.item END;

  -- insert
  UPDATE sh SET error = 'there is no room for more: 4000 values at most, in all tables'
    WHERE verb = 'insert' AND tab <> 'process' AND
      (SELECT count(*) FROM stored) + tuple * (SELECT count(*) FROM col c, sh s
                                               WHERE c.tab = s.tab) > 4000;
  UPDATE sh SET error = 'that is too much text to keep'
    WHERE verb = 'update' AND tab <> 'process' AND
      coalesce((SELECT sum(length(s)) FROM stored), 0) +
      coalesce((SELECT sum(length(s)) FROM result), 0) > 200000;
  INSERT INTO stored
    SELECT sh.tab, serial.row + n.i, c.name, NULL, NULL, NULL
    FROM sh JOIN serial ON sh.verb = 'insert' AND sh.tab <> 'process' AND sh.error IS NULL
    JOIN n ON n.i < sh.tuple JOIN col c ON c.tab = sh.tab;
  UPDATE stored SET n = r.n, s = r.s FROM result r
    WHERE (SELECT verb FROM sh) = 'insert' AND stored.tab = (SELECT tab FROM sh)
      AND stored.row = r.item / 64 + (SELECT row FROM serial)
      AND stored.col = r.col;
  UPDATE serial SET row = row + (SELECT tuple FROM sh)
    WHERE (SELECT verb FROM sh) = 'insert';
  INSERT INTO out
    SELECT 0, 0, CAST(sh.tuple AS TEXT) || CASE sh.tuple WHEN 1 THEN ' row' ELSE ' rows' END || ' in', 8421504
    FROM sh WHERE sh.verb = 'insert' AND sh.tab <> 'process' AND sh.error IS NULL;

  -- insert into process: the name is a program's, and it is started.
  UPDATE sh SET error = 'give a process the name of a program, and nothing else'
    WHERE verb = 'insert' AND tab = 'process' AND (
      SELECT count(*) FROM result r JOIN program p ON p.name = upper(r.s)
      WHERE r.col = 'name' AND p.name <> 'SHELL') <> (SELECT count(*) FROM result);
  UPDATE sh SET error = 'too many are waiting to be started'
    WHERE verb = 'insert' AND tab = 'process'
      AND (SELECT count(*) FROM request) + tuple > 100;
  INSERT INTO request (id, program)
    SELECT c.next_request + r.item, p.name
    FROM sh JOIN result r ON sh.verb = 'insert' AND sh.tab = 'process' AND sh.error IS NULL
    JOIN program p ON p.name = upper(r.s) JOIN clock c ON c.tick >= 0;
  UPDATE clock SET next_request = next_request + 8192;
  INSERT INTO out SELECT 0, 0, CAST(tuple AS TEXT) || ' to be started', 8421504
    FROM sh WHERE verb = 'insert' AND tab = 'process' AND error IS NULL;

  -- update
  UPDATE stored SET n = r.n, s = r.s FROM result r
    WHERE (SELECT verb FROM sh) = 'update' AND (SELECT error FROM sh) IS NULL AND stored.tab = (SELECT tab FROM sh)
      AND stored.row = r.row AND stored.col = r.col;
  UPDATE sh SET error = 'of a process only the weight can be set, from 1 to 1000'
    WHERE verb = 'update' AND tab = 'process' AND (
      SELECT count(*) FROM result WHERE col = 'weight' AND n BETWEEN 1 AND 1000
    ) <> (SELECT count(*) FROM result);
  UPDATE process SET weight = r.n FROM result r
    WHERE (SELECT error FROM sh) IS NULL AND (SELECT verb FROM sh) = 'update'
      AND (SELECT tab FROM sh) = 'process' AND r.row = process.pid + 1;

  -- delete. A process has until the end of this interrupt; the idle loop
  -- is not one.
  DELETE FROM rowset WHERE row = 1 AND (SELECT verb FROM sh) = 'delete'
    AND (SELECT tab FROM sh) = 'process';
  UPDATE stored SET dead = 1 FROM rowset r
    WHERE (SELECT verb FROM sh) = 'delete' AND stored.tab = (SELECT tab FROM sh)
      AND stored.row = r.row;
  DELETE FROM stored WHERE dead = 1;
  UPDATE process SET state = 'KILLED' FROM rowset r
    WHERE (SELECT verb FROM sh) = 'delete' AND (SELECT tab FROM sh) = 'process'
      AND r.row = process.pid + 1;
  INSERT INTO out
    SELECT 0, 0, CAST((SELECT count(*) FROM rowset) AS TEXT) ||
      CASE (SELECT count(*) FROM rowset) WHEN 1 THEN ' row ' ELSE ' rows ' END ||
      CASE sh.verb WHEN 'delete' THEN 'gone' ELSE 'changed' END, 8421504
    FROM sh WHERE sh.verb IN ('update', 'delete') AND sh.error IS NULL;

  -- create, drop
  UPDATE sh SET error = 'that is as many tables and columns as there can be'
    WHERE verb = 'create' AND (SELECT count(*) FROM col) + (SELECT count(*) FROM names) > 300;
  INSERT INTO tab SELECT serial.tab, sh.tab, 'user' FROM serial, sh
    WHERE sh.verb = 'create' AND sh.error IS NULL;
  INSERT INTO col SELECT sh.tab, names.i, names.name FROM names, sh
    WHERE sh.verb = 'create' AND sh.error IS NULL;
  UPDATE serial SET tab = tab + 1;
  DELETE FROM tab WHERE (SELECT verb FROM sh) = 'drop' AND name = (SELECT tab FROM sh);
  DELETE FROM col WHERE (SELECT verb FROM sh) = 'drop' AND tab = (SELECT tab FROM sh);
  DELETE FROM stored WHERE (SELECT verb FROM sh) = 'drop' AND tab = (SELECT tab FROM sh);
  INSERT INTO out SELECT 0, 0, sh.tab || CASE sh.verb WHEN 'drop' THEN ' is no more'
      ELSE ' is a table' END, 8421504
    FROM sh WHERE sh.verb IN ('create', 'drop') AND sh.error IS NULL;

  -- create program: its statements are what is between the semicolons, each to
  -- begin with a word that a statement begins with.
  DELETE FROM piece;
  INSERT INTO piece SELECT 0, start - 1 FROM sh WHERE verb = 'program' AND start < 1000;
  INSERT INTO piece
    SELECT row_number() OVER (), t.i FROM sh JOIN token t ON sh.verb = 'program'
    WHERE t.key = '#end' AND t.kind = 's' AND t.i >= sh.start;
  INSERT INTO piece SELECT max(nr) + 1, (SELECT length(line) + 1 FROM sh)
    FROM piece HAVING count(*) > 0;
  UPDATE sh SET error = 'there is a program called ' || tab
    WHERE verb = 'program' AND (SELECT count(*) FROM program p, sh s
                                WHERE p.name = upper(s.tab)) > 0;
  UPDATE sh SET error = 'no program called ' || tab
    WHERE verb = 'erase' AND (SELECT count(*) FROM program p, sh s
                              WHERE p.name = upper(s.tab)) = 0;
  UPDATE sh SET error = tab || ' is the kernel''s, and doesn''t let you do that'
    WHERE verb = 'erase' AND error IS NULL AND (
      SELECT count(*) FROM program p, sh s
      WHERE p.name = upper(s.tab) AND p.image = 'RUNNER') = 0;
  UPDATE sh SET error = 'that is as many programs as there can be'
    WHERE verb = 'program' AND error IS NULL AND
      (SELECT count(*) FROM script) + (SELECT count(*) FROM piece) > 300;
  INSERT INTO script
    SELECT upper(sh.tab), row_number() OVER (),
           trim(substr(sh.line, a.i + 1, b.i - a.i - 1))
    FROM sh JOIN piece a ON sh.error IS NULL JOIN piece b ON b.nr = a.nr + 1
    WHERE trim(substr(sh.line, a.i + 1, b.i - a.i - 1)) <> '';
  INSERT INTO program SELECT upper(sh.tab), 2, serial.tab + 1000, 'RUNNER'
    FROM sh, serial WHERE sh.verb = 'program' AND sh.error IS NULL;
  UPDATE sh SET error = 'a program has to do something'
    WHERE verb = 'program' AND error IS NULL AND (
      SELECT count(*) FROM script c, sh s WHERE c.program = upper(s.tab)) = 0;
  UPDATE sh SET error = 'a statement of it doesn''t begin like one'
    WHERE verb = 'program' AND error IS NULL AND (
      SELECT count(*) FROM script c, sh s WHERE c.program = upper(s.tab)) <> (
      SELECT count(*) FROM piece a
      JOIN piece b ON b.nr = a.nr + 1
      JOIN token t ON t.i > a.i AND t.i < b.i
      JOIN rule r ON r.state = 'start' AND r.key = t.key
      WHERE t.kind = 'w' AND
        trim(substr((SELECT line FROM sh), a.i + 1, t.i - a.i - 1)) = '');
  -- What was wrong is taken back, and what is dropped goes.
  DELETE FROM script WHERE program = (
    SELECT upper(tab) FROM sh WHERE (verb = 'erase' AND error IS NULL)
      OR (verb = 'program' AND error IN ('a program has to do something',
                                         'a statement of it doesn''t begin like one')));
  DELETE FROM program WHERE name = (
    SELECT upper(tab) FROM sh WHERE (verb = 'erase' AND error IS NULL)
      OR (verb = 'program' AND error IN ('a program has to do something',
                                         'a statement of it doesn''t begin like one')));
  DELETE FROM request WHERE program = (
    SELECT upper(tab) FROM sh WHERE verb = 'erase' AND error IS NULL);
  INSERT INTO out SELECT 0, 0, sh.tab || CASE sh.verb WHEN 'erase' THEN ' is no more'
      ELSE ' is a program: INSERT INTO process (name) VALUES (''' || sh.tab || ''') runs it' END, 8421504
    FROM sh WHERE sh.verb IN ('program', 'erase') AND sh.error IS NULL;

  UPDATE sh SET error = 'only a program can ' || verb
    WHERE verb IN ('sleep', 'repeat') AND pid IS NULL;
  UPDATE sh SET error = 'an hour is the longest sleep'
    WHERE verb = 'sleep' AND lim > 3600000;
  UPDATE sh SET nap = (lim + 9) / 10 WHERE verb = 'sleep' AND error IS NULL;
  UPDATE run SET times = times + 1
    WHERE pid = (SELECT pid FROM sh WHERE verb = 'repeat');
  UPDATE run SET at = 0
    WHERE pid = (SELECT pid FROM sh WHERE verb = 'repeat')
      AND times < coalesce((SELECT lim FROM sh), times + 1);

  INSERT INTO phys (address, value)
    SELECT s.base + y.i * s.pitch + x.i * 8, 0
    FROM sh JOIN screen s ON sh.verb = 'clear' JOIN n y ON y.i < s.height - 20
    JOIN n x ON x.i < s.width / 2;
  UPDATE console SET line = 0 WHERE (SELECT verb FROM sh) = 'clear';

  INSERT INTO out SELECT h.i, 0, h.text, 12632256 FROM help h, sh WHERE sh.verb = 'help';

  -- create database: disk.sql looks at the disk first.
  UPDATE sh SET error = CASE
      WHEN (SELECT present FROM disk) = 0 THEN 'there is no disk'
      WHEN (SELECT ready FROM disk) = 1 THEN 'there is a database on it already'
      ELSE 'too much was said before: make it before the tables' END
    WHERE verb = 'database' AND ((SELECT present FROM disk) = 0
      OR (SELECT ready FROM disk) = 1 OR (SELECT lost FROM disk) = 1);
  UPDATE disk SET lba = 0
    WHERE (SELECT verb FROM sh WHERE error IS NULL) = 'database';
  UPDATE sh SET mode = 'blank' WHERE verb = 'database' AND error IS NULL;

  -- What changed the tables is remembered, for the disk. When none are left
  -- there is nothing to remember, and a database starts over.
  INSERT INTO journal
    SELECT coalesce((SELECT max(id) FROM journal), 0) + 1, trim(sh.line) FROM sh
    WHERE sh.quiet <> 1 AND sh.error IS NULL
      AND (sh.verb IN ('create', 'drop', 'program', 'erase')
        OR (sh.verb = 'insert' AND sh.tab <> 'process')
        OR (sh.verb IN ('update', 'delete') AND sh.tab <> 'process'
            AND (SELECT count(*) FROM rowset) > 0));
  UPDATE disk SET lost = 1 WHERE (SELECT count(*) FROM journal) > 500;
  DELETE FROM journal WHERE (SELECT lost FROM disk) = 1;
  UPDATE disk SET lost = 0, made = made + ready, fresh = ready, seq = seq * (1 - ready)
    WHERE (SELECT count(*) FROM sh WHERE verb IN ('drop', 'erase') AND quiet <> 1 AND error IS NULL) = 1
      AND (SELECT count(*) FROM tab WHERE kind = 'user') + (SELECT count(*) FROM script) = 0;
  DELETE FROM journal
    WHERE (SELECT count(*) FROM sh WHERE verb IN ('drop', 'erase') AND quiet <> 1 AND error IS NULL) = 1
      AND (SELECT count(*) FROM tab WHERE kind = 'user') + (SELECT count(*) FROM script) = 0;
  DELETE FROM out WHERE (SELECT quiet FROM sh) = 1
     OR ((SELECT quiet FROM sh) = 2 AND (SELECT verb FROM sh) <> 'select');
END;

-- One row, and at the end how many there were. Which one: of the rows left,
-- those that are first by the first key; of those by the second, and so on,
-- a key each step.
CREATE TRIGGER print AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'print' BEGIN
  INSERT INTO picked SELECT row, NULL, NULL, NULL FROM rowset
    WHERE (SELECT pc FROM sh) < 0;
  UPDATE sh SET pc = pc + 1;
  UPDATE picked SET n = o.n, s = o.s FROM sorted o
    WHERE o.item = (SELECT pc FROM sh) AND o.row = picked.row;
  DELETE FROM tmp;
  INSERT INTO tmp SELECT row, n, s FROM picked
    WHERE (SELECT count(*) FROM downward d, sh WHERE d.item = sh.pc) = 0
    ORDER BY n, s, row LIMIT 1;
  INSERT INTO tmp SELECT row, n, s FROM picked
    WHERE (SELECT count(*) FROM downward d, sh WHERE d.item = sh.pc) > 0
    ORDER BY n DESC, s DESC, row LIMIT 1;
  UPDATE picked SET keep = 1 FROM tmp
    WHERE (SELECT pc FROM sh) >= (SELECT keys FROM sh)
       OR picked.n = tmp.n OR picked.s = tmp.s
       OR (picked.n IS NULL AND picked.s IS NULL
           AND tmp.n IS NULL AND tmp.s IS NULL);
  DELETE FROM picked WHERE keep IS NULL;
  UPDATE picked SET keep = NULL;
  UPDATE sh SET mode = 'row' WHERE pc >= keys - 1;
END;

CREATE TRIGGER print_row AFTER INSERT ON interrupt
WHEN (SELECT mode FROM sh) = 'row' BEGIN
  DELETE FROM picked WHERE row <> (SELECT min(row) FROM picked);
  DELETE FROM picked WHERE (SELECT done FROM sh) >= (SELECT lim FROM sh);
  DELETE FROM rowset WHERE row = (SELECT row FROM picked);
  -- Numbers to the right, everything else to the left.
  INSERT INTO out
    SELECT 0,
      h.x + CASE WHEN r.n IS NULL THEN 0 ELSE h.width - length(CAST(r.n AS TEXT)) END,
      coalesce(r.s, CAST(r.n AS TEXT), 'null'),
      CASE WHEN r.n IS NULL AND r.s IS NULL THEN 6316128 ELSE 16777215 END
    FROM picked p JOIN result r ON r.row = p.row JOIN head h ON h.item = r.item;
  UPDATE sh SET done = done + 1 WHERE (SELECT count(*) FROM picked) = 1;
  INSERT INTO out
    SELECT 0, 0, CAST(done AS TEXT) || CASE done WHEN 1 THEN ' row' ELSE ' rows' END, 8421504
    FROM sh WHERE (SELECT count(*) FROM picked) = 0;
  UPDATE sh SET pc = -1, mode = CASE
      WHEN (SELECT count(*) FROM picked) = 0 THEN 'done' ELSE 'print' END;
  DELETE FROM picked;
END;

CREATE TRIGGER report_error AFTER INSERT ON interrupt
WHEN (SELECT error FROM sh) IS NOT NULL BEGIN
  DELETE FROM out;
  INSERT INTO out SELECT 0, 0, error, 16733525 FROM sh WHERE pid IS NULL;
  -- A program that makes a mistake ends there.
  INSERT INTO out
    SELECT 0, 0, lower(p.name) || ' (' || CAST(p.pid AS TEXT) || ') failed: ' || sh.error, 16733525
    FROM sh JOIN process p ON p.pid = sh.pid;
  UPDATE process SET state = 'CRASHED' WHERE pid = (SELECT pid FROM sh);
  UPDATE sh SET error = NULL, mode = 'done';
END;

CREATE TRIGGER done AFTER INSERT ON interrupt
WHEN (SELECT mode FROM sh) = 'done' BEGIN
  UPDATE sh SET mode = 'settle';
END;

-- There is always a shell.
CREATE TRIGGER respawn AFTER INSERT ON interrupt
WHEN (SELECT count(*) FROM process WHERE name = 'SHELL') = 0
 AND (SELECT count(*) FROM request WHERE program = 'SHELL') = 0 BEGIN
  INSERT INTO request (id, program) VALUES (0, 'SHELL');
  INSERT INTO out VALUES
    (0, 0, 'You have deleted the shell. Here is another one.', 16753920);
  UPDATE sh SET mode = 'idle' WHERE pid IS NULL;
  UPDATE input SET dirty = 1;
END;

-- The same for the statement of a program that is no more.
CREATE TRIGGER orphan AFTER INSERT ON interrupt
WHEN (SELECT pid FROM sh) IS NOT NULL
 AND (SELECT count(*) FROM process WHERE pid = (SELECT pid FROM sh)) = 0 BEGIN
  UPDATE sh SET mode = 'idle', pid = NULL, nap = NULL;
  UPDATE input SET dirty = 1;
END;

-- --------------------------------------------------------------- drawing ---

-- Prints `out` below what is there, moving that up when it doesn't fit;
-- room for the prompt, which can be two lines, is always left.
CREATE TRIGGER print_out AFTER INSERT ON interrupt
WHEN (SELECT count(*) FROM out) > 0 BEGIN
  SELECT line, x, text FROM out ORDER BY line, x;
  INSERT INTO phys (address, value)
    SELECT s.base + y.i * s.pitch + x.i * 8, phys.value
    FROM screen s
    JOIN console c ON c.line + (SELECT max(line) + 3 FROM out) > c.lines
    JOIN n y ON y.i < (c.lines * 2 - c.line - (SELECT max(line) + 3 FROM out)) * 20
    JOIN n x ON x.i < s.width / 2
    JOIN phys ON phys.address = s.base + x.i * 8 +
      (y.i + (c.line + (SELECT max(line) + 3 FROM out) - c.lines) * 20) * s.pitch;
  UPDATE console SET line = lines - (SELECT max(line) + 3 FROM out)
    WHERE line + (SELECT max(line) + 3 FROM out) > lines;
  INSERT INTO phys (address, value)
    SELECT s.base + (c.line * 20 + y.i) * s.pitch + x.i * 8, 0
    FROM screen s, console c, n y, n x
    WHERE y.i < (SELECT max(line) + 3 FROM out) * 20 AND x.i < s.width / 2;
  INSERT INTO phys (address, value)
    SELECT s.base + ((c.line + o.line) * 20 + 2 + (b.i / 6) * 2 + v.i) * s.pitch
             + ((o.x + t.i) * 6 + b.i % 6) * 8,
           ((g.bits >> b.i) & 1) * o.rgb * 4294967297
    FROM out o
    JOIN screen s ON s.base > 0
    JOIN console c ON c.lines > 0
    JOIN n t ON t.i < length(o.text) AND o.x + t.i < c.cols
    JOIN glyph g ON g.ch = substr(o.text, t.i + 1, 1)
    JOIN dot b ON b.i >= 0
    JOIN half v ON v.i >= 0;
  UPDATE console SET line = line + (SELECT max(line) + 1 FROM out);
  DELETE FROM out;
  UPDATE input SET dirty = 1;
END;

-- The prompt, and what is being typed: 200 characters at most, on two lines.
CREATE TRIGGER prompt AFTER INSERT ON interrupt
WHEN (SELECT dirty FROM input) = 1
 AND ((SELECT mode FROM sh) = 'idle' OR (SELECT pid FROM sh) IS NOT NULL) BEGIN
  UPDATE input SET prompt = 'sql> ' || text || '_';
  DELETE FROM shown;
  INSERT INTO shown
    SELECT n.i, g.bits, CASE WHEN n.i < 5 THEN 5308240 ELSE 16777215 END
    FROM input JOIN n ON n.i < length(input.text) + 6
    JOIN glyph g ON g.ch = substr(input.prompt, n.i + 1, 1);
  -- Longer lines from the history, and what was deleted, leave nothing.
  INSERT INTO phys (address, value)
    SELECT s.base + (c.line * 20 + y.i) * s.pitch + x.i * 8, 0
    FROM input JOIN screen s ON s.base > 0 JOIN console c ON c.lines > 0
    JOIN n y ON y.i < 40 JOIN n x ON x.i < s.width / 2
    WHERE length(input.text) + 6 < (SELECT drawn FROM input);
  INSERT INTO phys (address, value)
    SELECT s.base + ((c.line + t.i / c.cols) * 20 + 2 + (b.i / 6) * 2 + v.i) * s.pitch
             + (t.i % c.cols * 6 + b.i % 6) * 8,
           ((t.bits >> b.i) & 1) * t.rgb * 4294967297
    FROM shown t
    JOIN screen s ON s.base > 0
    JOIN console c ON c.lines > 0
    JOIN dot b ON b.i >= 0
    JOIN half v ON v.i >= 0;
  UPDATE input SET dirty = 0, drawn = length(text) + 6;
END;

-- What the programs write goes along the bottom.
CREATE TRIGGER status AFTER INSERT ON interrupt
WHEN (SELECT count(*) FROM written) > 0 BEGIN
  INSERT INTO phys (address, value)
    SELECT s.base + (c.lines * 20 + 2 + (b.i / 6) * 2 + v.i) * s.pitch
             + (((c.status + e.i) % c.cols) * 6 + b.i % 6) * 8,
           ((g.bits >> b.i) & 1) * 4235519 * 4294967297
    FROM written w
    JOIN screen s ON s.base > 0
    JOIN console c ON c.lines > 0
    JOIN n e ON e.i < 2
    JOIN glyph g ON g.code = CASE e.i WHEN 0 THEN w.code ELSE 32 END
    JOIN dot b ON b.i >= 0
    JOIN half v ON v.i >= 0;
  UPDATE console SET status = (status + 1) % cols;
  DELETE FROM written;
END;

