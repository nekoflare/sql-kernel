-- The shell. `make SQL=shell run-bios`, or `make distro`
--
-- Type SQL at it. What reads the SQL, and what carries it out, is SQL too:
--
--   lex     the line's characters are rows; a recursive CTE makes tokens
--   parse   the grammar is a table, `rule`; an expression becomes postfix
--   eval    one instruction a step, on every row at once: the stack of the
--           evaluator is a table, and an operator joins it with itself
--   finish  the changes are made, or the rows printed, one a step
--
-- A step is a system call of the process SHELL, which does nothing else. So
-- a long query is preempted like any program, and DELETE FROM process kills
-- the shell that is carrying it out. disk.sql has what happens before the first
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
  quiet INT                             -- it is the disk that is typing
);
INSERT INTO sh (mode, quiet) VALUES ('boot', 0);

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
  action TEXT, next TEXT, clause TEXT, prec INT, top TEXT, top_prec INT
);
CREATE TABLE op (d INT, name TEXT, prec INT);
CREATE TABLE names (i INT, name TEXT, ok INT);        -- columns written out
CREATE TABLE plan (                                   -- the postfix code
  i INT, clause TEXT, item INT, kind TEXT, n INT, s TEXT, inside INT, ok INT
);
CREATE TABLE unit (clause TEXT, item INT, name TEXT);   -- the expressions
CREATE TABLE work (id INT, clause TEXT, item INT);      -- not evaluated yet
CREATE TABLE ins (i INT, kind TEXT, n INT, s TEXT);     -- this step's code

CREATE TABLE cell (row INT, col TEXT, n INT, s TEXT);   -- the table read
CREATE TABLE rowset (row INT, keep INT);              -- its rows
CREATE TABLE stack (row INT, d INT, n INT, s TEXT);
CREATE TABLE tmp (row INT, n INT, s TEXT);
CREATE TABLE total (n INT, s TEXT);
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
  (11, 'disk', 'kernel');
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
  ('disk', 0, 'sectors'), ('disk', 1, 'statements'), ('disk', 2, 'made');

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

  (24, 'from', '#name', 'tab', 'tail', NULL),
  (25, 'tail', 'where', 'go', 'operand', 'where'),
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
  (73, 'after where', 'order', 'finish', 'by', NULL),
  (74, 'after where', 'limit', 'finish', 'limit', NULL),
  (75, 'after where', '#end', 'finish', 'run', NULL),
  (69, 'after order', ',', 'finish', 'operand', 'order'),
  (76, 'after order', 'asc', 'finish', 'sorted', NULL),
  (77, 'after order', 'desc', 'finish', 'sorted', NULL),
  (78, 'after order', 'limit', 'finish', 'limit', NULL),
  (79, 'after order', '#end', 'finish', 'run', NULL),
  (80, 'after value', ',', 'finish', 'operand', 'value'),
  (81, 'after value', ')', 'finish', 'tuple,', NULL),
  (82, 'after set', ',', 'finish', 'assign', 'set'),
  (83, 'after set', 'where', 'finish', 'operand', 'where'),
  (84, 'after set', '#end', 'finish', 'run', NULL);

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

INSERT INTO program VALUES ('SHELL', 8, 0);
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
 AND (SELECT mode FROM sh) = 'idle' BEGIN
  INSERT INTO out SELECT 0, 0, 'sql> ', 5308240 FROM input;
  INSERT INTO out SELECT 0, 5, substr(text, 1, cols - 5), 16777215
    FROM input, console;
  INSERT INTO out SELECT 1, 0, substr(text, cols - 4), 16777215
    FROM input, console WHERE length(text) > cols - 5;
  INSERT INTO history
    SELECT coalesce((SELECT max(id) FROM history), 0) + 1, text FROM input
    WHERE length(trim(text)) > 0;
  DELETE FROM history WHERE id <= (SELECT max(id) FROM history) - 100;
  DELETE FROM sh;
  INSERT INTO sh (mode, quiet, line, state, item, tuple, keys, agg, d, x, done)
    SELECT 'lex', 0, text || ' ', 'start', 0, 0, 0, 0, 0, 0, 0 FROM input;
  UPDATE input SET text = '', back = 0;
  UPDATE process SET state = 'READY'
    WHERE name = 'SHELL' AND state = 'WAITING';
END;

-- ------------------------------------------------------------------ steps ---

CREATE TABLE step (mode TEXT);     -- the mode, when this interrupt is a step
CREATE TRIGGER step AFTER INSERT ON interrupt BEGIN
  DELETE FROM step;
  INSERT INTO step SELECT sh.mode FROM sh, cpu
    WHERE NEW.vector = 128 AND cpu.rax = 6;
END;

-- Nothing to do: the process stands still until `enter`.
CREATE TRIGGER wait AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'idle' BEGIN
  UPDATE process SET state = 'WAITING' WHERE pid = (SELECT pid FROM current);
END;

CREATE TRIGGER lex AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'lex' BEGIN
  DELETE FROM ch; DELETE FROM lexed; DELETE FROM token; DELETE FROM op;
  DELETE FROM names; DELETE FROM plan; DELETE FROM unit; DELETE FROM work;
  DELETE FROM ins; DELETE FROM cell; DELETE FROM rowset; DELETE FROM stack;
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

  -- For every character what it is part of, and where that started: a word,
  -- a number, a string (q, and Q after a
  -- quote that may be its last), a sign, or nothing.
  INSERT INTO lexed WITH RECURSIVE walk(i, st, start) AS (
    SELECT 0, '', 0
    UNION ALL
    SELECT ch.i,
      CASE WHEN w.st = 'q' THEN CASE ch.class WHEN 'quote' THEN 'Q' ELSE 'q' END
           WHEN w.st = 'Q' AND ch.class = 'quote' THEN 'q'
           WHEN w.st = 'w' AND ch.class = 'digit' THEN 'w'
           ELSE CASE ch.class WHEN 'space' THEN '' WHEN 'quote' THEN 'q'
                WHEN 'word' THEN 'w' WHEN 'digit' THEN 'n' ELSE 's' END END,
      CASE WHEN w.st = 'q' OR (w.st = 'Q' AND ch.class = 'quote')
             OR (w.st = 'w' AND ch.class IN ('word', 'digit'))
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
          (SELECT max(i) FROM token WHERE i < 1000);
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
  UPDATE now SET action = 'pop' WHERE top_prec > 0 AND (
    action IN ('close', 'finish') OR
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
        WHEN 'close' THEN 'call' ELSE 'op' END,
      CASE now.action WHEN 'value' THEN now.n WHEN 'star' THEN 1 END,
      CASE now.action
        WHEN 'value' THEN CASE now.kind WHEN 'Q' THEN now.text END
        WHEN 'name' THEN now.key WHEN 'pop' THEN now.top
        WHEN 'test' THEN (SELECT state FROM sh) || ' null'
        WHEN 'close' THEN substr(now.top, 1, length(now.top) - 1) END,
      (SELECT count(*) FROM op JOIN function f ON op.name = f.name || '('
       WHERE f.agg = 1), NULL
    FROM now, sh
    WHERE now.action IN ('value', 'name', 'star', 'pop', 'test')
       OR (now.action = 'close' AND now.top <> '(');
  UPDATE sh SET agg = 1
    WHERE (SELECT count(*) FROM plan JOIN function f ON f.name = plan.s
           WHERE plan.kind = 'call' AND f.agg = 1) > 0;
  DELETE FROM op WHERE d = (SELECT max(d) FROM op)
    AND (SELECT action FROM now) IN ('pop', 'close');
  INSERT INTO op
    SELECT coalesce((SELECT max(d) FROM op), 0) + 1,
      CASE now.action WHEN 'call' THEN now.key || '('
        WHEN 'unary' THEN CASE now.key WHEN '-' THEN 'neg' ELSE 'not' END
        ELSE now.key END,
      CASE now.action WHEN 'binary' THEN now.prec
        WHEN 'unary' THEN CASE now.key WHEN '-' THEN 12 ELSE 3 END ELSE 0 END
    FROM now WHERE now.action IN ('binary', 'unary', 'open', 'call');

  -- An expression is done: it is called what was typed.
  INSERT INTO unit
    SELECT sh.clause, sh.item, trim(substr(sh.line, sh.start, now.i - sh.start))
    FROM sh, now WHERE now.action = 'finish';
  INSERT INTO downward SELECT sh.item FROM sh, now
    WHERE now.action = 'finish' AND now.key = 'desc';
  UPDATE sh SET start = NULL, item = CASE
      WHEN clause = 'item' THEN item + 64
      WHEN clause IN ('value', 'set', 'order') THEN item + 1 ELSE 0 END
    WHERE (SELECT action FROM now) = 'finish';

  -- The rest of the statement.
  UPDATE sh SET verb = (SELECT key FROM now)
    WHERE (SELECT action FROM now) = 'verb';
  UPDATE sh SET tab = (SELECT key FROM now)
    WHERE (SELECT action FROM now) = 'tab';
  UPDATE sh SET lim = (SELECT n FROM now)
    WHERE (SELECT action FROM now) = 'limit';
  UPDATE unit SET name = (SELECT text FROM now)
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
  UPDATE sh SET item = 0 WHERE state = 'operand' AND clause = 'where'
     OR (SELECT key FROM now) = 'by';
  UPDATE sh SET mode = 'check' WHERE state = 'run';
  UPDATE sh SET mode = 'done' WHERE state = 'nothing';
END;

-- Does all of it exist? And what is to be done, in what order.
CREATE TRIGGER check_names AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'check' BEGIN
  UPDATE names SET ok = 1 FROM col c
    WHERE c.tab = (SELECT tab FROM sh) AND c.name = names.name;
  UPDATE plan SET ok = 1 FROM col c
    WHERE plan.kind = 'col' AND c.tab = (SELECT tab FROM sh)
      AND c.name = plan.s AND (SELECT verb FROM sh) <> 'insert';
  INSERT INTO names SELECT c.i, c.name, 1 FROM col c, sh
    WHERE sh.verb = 'insert' AND c.tab = sh.tab
      AND (SELECT count(*) FROM names) = 0;

  UPDATE sh SET mode = 'load';
  UPDATE sh SET error = 'no table called ' || tab
    WHERE error IS NULL AND tab IS NOT NULL AND verb <> 'create'
      AND (SELECT count(*) FROM tab t, sh s WHERE t.name = s.tab) = 0;
  UPDATE sh SET error = 'there is a table called ' || tab
    WHERE error IS NULL AND verb = 'create'
      AND (SELECT count(*) FROM tab t, sh s WHERE t.name = s.tab) > 0;
  UPDATE sh SET error = tab || ' is the kernel''s, and doesn''t let you do that'
    WHERE error IS NULL AND verb IN ('insert', 'update', 'delete', 'drop')
      AND (SELECT count(*) FROM tab t, sh s WHERE t.name = s.tab AND (
             t.kind = 'kernel' OR (t.kind = 'live' AND s.verb = 'drop'))) > 0;
  UPDATE sh SET error = 'no column called ' ||
      (SELECT min(s) FROM plan WHERE kind = 'col' AND ok IS NULL)
    WHERE error IS NULL
      AND (SELECT count(*) FROM plan WHERE kind = 'col' AND ok IS NULL) > 0;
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
  UPDATE sh SET error = 'count, sum, min and max go after SELECT'
    WHERE error IS NULL AND (
      SELECT count(*) FROM plan JOIN function f ON f.name = plan.s
      WHERE plan.kind = 'call' AND f.agg = 1
        AND (plan.clause <> 'item' OR plan.inside > 1)) > 0;
  UPDATE sh SET error = 'next to count, sum, min or max a column needs one too'
    WHERE error IS NULL AND agg = 1 AND (
      SELECT count(*) FROM plan WHERE clause = 'item' AND inside = 0
        AND kind IN ('col', 'star')) > 0;
  UPDATE sh SET error = '* stands alone, and needs a FROM'
    WHERE error IS NULL AND (
      (SELECT count(*) FROM plan WHERE kind = 'star') >
      (SELECT count(*) FROM plan p JOIN unit u
         ON u.name = '*' AND u.clause = p.clause AND u.item = p.item
       WHERE p.kind = 'star' AND p.clause = 'item')
      OR (tab IS NULL AND
          (SELECT count(*) FROM plan WHERE kind = 'star') > 0));

  -- `*` is every column.
  INSERT INTO unit
    SELECT 'item', p.item + c.i, c.name FROM plan p, col c, sh
    WHERE p.kind = 'star' AND c.tab = sh.tab AND sh.error IS NULL;
  DELETE FROM unit WHERE name = '*';
  INSERT INTO plan
    SELECT 1000 + c.i, 'item', p.item + c.i, 'col', NULL, c.name, 0, 1
    FROM plan p, col c, sh
    WHERE p.kind = 'star' AND c.tab = sh.tab AND sh.error IS NULL;
  DELETE FROM plan WHERE kind = 'star';

  -- First what picks the rows, then their order, then their values.
  INSERT INTO work SELECT 1, clause, item FROM unit WHERE clause = 'where';
  INSERT INTO work SELECT 2 + item, clause, item FROM unit WHERE clause = 'order';
  UPDATE sh SET keys = (SELECT count(*) FROM unit WHERE clause = 'order');
  INSERT INTO work SELECT 9999, 'group', 0 FROM sh WHERE agg = 1;
  INSERT INTO work SELECT 10000 + item, clause, item FROM unit
    WHERE clause IN ('item', 'set', 'value');
END;

-- The table, as cells. Row 0 is the one an aggregate leaves.
CREATE TRIGGER load AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'load' BEGIN
  INSERT INTO cell SELECT s.row, s.col, s.n, s.s FROM stored s, sh
    WHERE s.tab = sh.tab;

  INSERT INTO cell SELECT t.id, 'name', NULL, t.name FROM tab t, sh WHERE sh.tab = 'tables';
  INSERT INTO cell SELECT t.id, 'kind', NULL, t.kind FROM tab t, sh WHERE sh.tab = 'tables';

  INSERT INTO cell SELECT t.id * 100 + c.i, 'tab', NULL, c.tab FROM tab t, col c, sh WHERE sh.tab = 'columns' AND c.tab = t.name;
  INSERT INTO cell SELECT t.id * 100 + c.i, 'i', c.i, NULL FROM tab t, col c, sh WHERE sh.tab = 'columns' AND c.tab = t.name;
  INSERT INTO cell SELECT t.id * 100 + c.i, 'name', NULL, c.name FROM tab t, col c, sh WHERE sh.tab = 'columns' AND c.tab = t.name;

  INSERT INTO cell SELECT p.pid + 1, 'pid', p.pid, NULL FROM process p, sh WHERE sh.tab = 'process';
  INSERT INTO cell SELECT p.pid + 1, 'name', NULL, p.name FROM process p, sh WHERE sh.tab = 'process';
  INSERT INTO cell SELECT p.pid + 1, 'state', NULL, CASE WHEN p.pid = (SELECT pid FROM current) THEN 'RUNNING' ELSE p.state END FROM process p, sh WHERE sh.tab = 'process';
  INSERT INTO cell SELECT p.pid + 1, 'weight', p.weight, NULL FROM process p, sh WHERE sh.tab = 'process';
  INSERT INTO cell SELECT p.pid + 1, 'ticks', p.ticks, NULL FROM process p, sh WHERE sh.tab = 'process';
  INSERT INTO cell SELECT p.pid + 1, 'share', p.share, NULL FROM process p, sh WHERE sh.tab = 'process';
  INSERT INTO cell SELECT p.pid + 1, 'vruntime', p.vruntime, NULL FROM process p, sh WHERE sh.tab = 'process';
  INSERT INTO cell SELECT p.pid + 1, 'rip', p.rip, NULL FROM process p, sh WHERE sh.tab = 'process';
  INSERT INTO cell SELECT p.pid + 1, 'cr3', p.cr3, NULL FROM process p, sh WHERE sh.tab = 'process';

  INSERT INTO cell SELECT p.scancode + 1, 'name', NULL, p.name FROM program p, sh WHERE sh.tab = 'program';
  INSERT INTO cell SELECT p.scancode + 1, 'weight', p.weight, NULL FROM program p, sh WHERE sh.tab = 'program';

  INSERT INTO cell SELECT f.address, 'address', f.address, NULL FROM frame f, sh WHERE sh.tab = 'frame';
  INSERT INTO cell SELECT f.address, 'pid', f.pid, NULL FROM frame f, sh WHERE sh.tab = 'frame';
  INSERT INTO cell SELECT f.address, 'part', NULL, f.part FROM frame f, sh WHERE sh.tab = 'frame';

  INSERT INTO cell SELECT m.base + 1, 'base', m.base, NULL FROM memory_map m, sh WHERE sh.tab = 'memory_map';
  INSERT INTO cell SELECT m.base + 1, 'length', m.length, NULL FROM memory_map m, sh WHERE sh.tab = 'memory_map';
  INSERT INTO cell SELECT m.base + 1, 'type', NULL, m.type FROM memory_map m, sh WHERE sh.tab = 'memory_map';

  INSERT INTO cell SELECT 1, 'bootloader', NULL, b.bootloader FROM boot_info b, sh WHERE sh.tab = 'boot_info';
  INSERT INTO cell SELECT 1, 'version', NULL, b.bootloader_version FROM boot_info b, sh WHERE sh.tab = 'boot_info';
  INSERT INTO cell SELECT 1, 'firmware', NULL, b.firmware FROM boot_info b, sh WHERE sh.tab = 'boot_info';
  INSERT INTO cell SELECT 1, 'width', b.framebuffer_width, NULL FROM boot_info b, sh WHERE sh.tab = 'boot_info';
  INSERT INTO cell SELECT 1, 'height', b.framebuffer_height, NULL FROM boot_info b, sh WHERE sh.tab = 'boot_info';
  INSERT INTO cell SELECT 1, 'cr3', b.cr3, NULL FROM boot_info b, sh WHERE sh.tab = 'boot_info';

  INSERT INTO cell SELECT 1, 'tick', c.tick, NULL FROM clock c, sh WHERE sh.tab = 'clock';
  INSERT INTO cell SELECT 1, 'booted', b.boot_time, NULL FROM boot_info b, sh WHERE sh.tab = 'clock';

  INSERT INTO cell SELECT r.id, 'state', NULL, r.state FROM rule r, sh WHERE sh.tab = 'grammar';
  INSERT INTO cell SELECT r.id, 'token', NULL, r.key FROM rule r, sh WHERE sh.tab = 'grammar';
  INSERT INTO cell SELECT r.id, 'action', NULL, r.action FROM rule r, sh WHERE sh.tab = 'grammar';
  INSERT INTO cell SELECT r.id, 'next', NULL, r.next FROM rule r, sh WHERE sh.tab = 'grammar';

  INSERT INTO cell SELECT h.id, 'id', h.id, NULL FROM history h, sh WHERE sh.tab = 'history';
  INSERT INTO cell SELECT h.id, 'text', NULL, h.text FROM history h, sh WHERE sh.tab = 'history';

  INSERT INTO cell SELECT 1, 'sectors', d.sectors, NULL FROM disk d, sh WHERE sh.tab = 'disk' AND d.present = 1;
  INSERT INTO cell SELECT 1, 'statements', CASE d.ready WHEN 1 THEN d.seq END, NULL FROM disk d, sh WHERE sh.tab = 'disk' AND d.present = 1;
  INSERT INTO cell SELECT 1, 'made', CASE d.ready WHEN 1 THEN d.made END, NULL FROM disk d, sh WHERE sh.tab = 'disk' AND d.present = 1;

  INSERT INTO rowset (row)
    SELECT cell.row FROM cell JOIN col c ON c.name = cell.col JOIN sh ON c.tab = sh.tab
    WHERE c.i = 0 AND sh.verb <> 'insert';
  INSERT INTO rowset (row) SELECT 1 FROM sh WHERE tab IS NULL OR verb = 'insert';
  UPDATE sh SET mode = 'eval';
END;

-- One instruction, on all rows.
CREATE TRIGGER eval AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'eval' BEGIN
  UPDATE sh SET mode = 'finish' WHERE (SELECT count(*) FROM work) = 0;
  UPDATE sh SET unit = w.id, clause = w.clause, item = w.item, pc = 0, d = 0
    FROM work w WHERE sh.unit IS NULL AND w.id = (SELECT min(id) FROM work);
  DELETE FROM ins;
  INSERT INTO ins SELECT p.i, p.kind, p.n, p.s FROM plan p, sh
    WHERE p.clause = sh.clause AND p.item = sh.item AND p.i > sh.pc
    ORDER BY p.i LIMIT 1;
  UPDATE sh SET pc = ins.i FROM ins;
  UPDATE sh SET error = 'that is too much at once: try a WHERE'
    WHERE (SELECT count(*) FROM stack) + (SELECT count(*) FROM rowset) > 1000;

  -- Text that is made in a step has to fit in what there is for it, too.
  UPDATE sh SET error = 'that is too much text at once'
    WHERE (SELECT sum(length(s)) FROM stack) > 50000
       OR (SELECT sum(length(s)) FROM result) > 100000;

  INSERT INTO stack SELECT r.row, sh.d + 1, ins.n, ins.s
    FROM ins, sh, rowset r WHERE ins.kind = 'push' AND sh.error IS NULL;
  INSERT INTO stack SELECT r.row, sh.d + 1, c.n, c.s
    FROM ins JOIN sh ON ins.kind = 'col' AND sh.error IS NULL
    JOIN cell c ON c.col = ins.s JOIN rowset r ON r.row = c.row;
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
            ELSE coalesce(NOT (a.n = b.n OR a.s = b.s), 1 = 1) END THEN 1
          ELSE 0 END
      END,
      CASE ins.s WHEN '||' THEN coalesce(a.s, CAST(a.n AS TEXT)) ||
                                coalesce(b.s, CAST(b.n AS TEXT)) END
    FROM ins JOIN sh ON ins.kind = 'op' AND ins.s IN (
        '+', '-', '*', '/', '%', '^', 'and', 'or', '||', '=', '<', '<=', '>',
        '>=', '<>', '!=', 'like')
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
  -- All rows' operands, for row 0. An aggregate always has a row, so whether
  -- it is one of these is asked afterwards.
  DELETE FROM total;
  INSERT INTO total
    SELECT
      CASE (SELECT s FROM ins) WHEN 'count' THEN count(a.n) + count(a.s)
        WHEN 'sum' THEN sum(a.n) WHEN 'min' THEN min(a.n) ELSE max(a.n) END,
      CASE (SELECT s FROM ins) WHEN 'min' THEN min(a.s)
        WHEN 'max' THEN max(a.s) END
    FROM stack a WHERE a.d = (SELECT d FROM sh) AND a.row > 0;
  INSERT INTO tmp SELECT 0, t.n, t.s
    FROM ins JOIN function f ON f.name = ins.s AND f.agg = 1 AND ins.kind = 'call'
    JOIN total t ON f.agg = 1;

  UPDATE sh SET d = d - 1 WHERE (SELECT kind FROM ins) = 'op'
    AND (SELECT s FROM ins) NOT IN ('neg', 'not', 'is null', 'is not null');
  DELETE FROM stack WHERE d >= (SELECT d FROM sh)
    AND (SELECT kind FROM ins) IN ('op', 'call');
  INSERT INTO stack SELECT t.row, sh.d, t.n, t.s FROM tmp t, sh, ins
    WHERE ins.kind IN ('op', 'call');
END;

-- An expression is evaluated: every row has one value on its stack.
CREATE TRIGGER consume AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'eval' AND (SELECT count(*) FROM ins) = 0
 AND (SELECT count(*) FROM work) > 0 BEGIN
  UPDATE rowset SET keep = 1 FROM stack
    WHERE (SELECT clause FROM sh) = 'where' AND stack.row = rowset.row
      AND stack.n <> 0;
  DELETE FROM rowset WHERE (SELECT clause FROM sh) = 'where' AND keep IS NULL;
  INSERT INTO sorted SELECT stack.row, sh.item, stack.n, stack.s FROM stack, sh
    WHERE sh.clause = 'order'
      AND (SELECT count(*) FROM sorted) + (SELECT count(*) FROM stack) <= 1000;
  INSERT INTO rowset (row) SELECT 0 FROM sh WHERE clause = 'group';

  UPDATE sh SET error = 'that is too much at once: fewer columns, or a WHERE'
    WHERE (SELECT count(*) FROM result) + (SELECT count(*) FROM rowset) > 1000
       OR (SELECT count(*) FROM sorted) + (SELECT count(*) FROM rowset) > 1000;
  INSERT INTO result SELECT stack.row, sh.item, NULL, stack.n, stack.s
    FROM stack, sh WHERE sh.clause IN ('item', 'set', 'value')
      AND sh.error IS NULL AND (sh.agg = 0 OR stack.row = 0);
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
  (0, 'SELECT things FROM table WHERE ... ORDER BY ... LIMIT n'),
  (1, 'INSERT INTO table (columns) VALUES (...), (...)'),
  (2, 'UPDATE table SET column = ..., ... WHERE ...'),
  (3, 'DELETE FROM table WHERE ...'),
  (4, 'CREATE TABLE table (columns)     DROP TABLE table     CLEAR'),
  (5, ''),
  (6, 'SELECT * FROM tables                          what there is'),
  (7, 'SELECT * FROM process                         what is running'),
  (8, 'INSERT INTO process (name) VALUES (''HARE'')    start a program'),
  (9, 'UPDATE process SET weight = 9 WHERE pid = 2   give it more of the CPU'),
  (10, 'DELETE FROM process WHERE pid = 2             kill it'),
  (11, 'CREATE DATABASE                               keep tables on the disk');

CREATE TRIGGER finish AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'finish' BEGIN
  -- select: the names, and then `print`.
  UPDATE sh SET pc = -1, mode = CASE verb WHEN 'select' THEN 'print' ELSE 'done' END;
  DELETE FROM picked;
  DELETE FROM rowset WHERE row > 0 AND (SELECT agg FROM sh) = 1;
  INSERT INTO out SELECT 0, h.x, h.name, 8421504 FROM head h;
  INSERT INTO out
    SELECT 1, h.x, substr('----------------------------------------------------------------------------------------------------', 1, h.width), 4210752
    FROM head h;

  -- Which column each value is for: the names are in the order of the values.
  UPDATE result SET col = names.name FROM names
    WHERE names.i = CASE (SELECT verb FROM sh) WHEN 'insert' THEN result.item % 64
                    ELSE result.item END;

  -- insert
  UPDATE sh SET error = 'there is no room for more: 1000 values at most, in all tables'
    WHERE verb = 'insert' AND tab <> 'process' AND
      (SELECT count(*) FROM stored) + tuple * (SELECT count(*) FROM col c, sh s
                                               WHERE c.tab = s.tab) > 1000;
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
    WHERE sh.quiet = 0 AND sh.error IS NULL AND sh.tab <> 'process'
      AND (sh.verb IN ('insert', 'create', 'drop')
        OR (sh.verb IN ('update', 'delete') AND (SELECT count(*) FROM rowset) > 0));
  UPDATE disk SET lost = 1 WHERE (SELECT count(*) FROM journal) > 500;
  DELETE FROM journal WHERE (SELECT lost FROM disk) = 1;
  UPDATE disk SET lost = 0, made = made + ready, fresh = ready, seq = seq * (1 - ready)
    WHERE (SELECT count(*) FROM sh WHERE verb = 'drop' AND quiet = 0 AND error IS NULL) = 1
      AND (SELECT count(*) FROM tab WHERE kind = 'user') = 0;
  DELETE FROM journal
    WHERE (SELECT count(*) FROM sh WHERE verb = 'drop' AND quiet = 0 AND error IS NULL) = 1
      AND (SELECT count(*) FROM tab WHERE kind = 'user') = 0;
  DELETE FROM out WHERE (SELECT quiet FROM sh) = 1;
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
  INSERT INTO out SELECT 0, 0, error, 16733525 FROM sh;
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
  UPDATE sh SET mode = 'idle';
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
WHEN (SELECT dirty FROM input) = 1 AND (SELECT mode FROM sh) = 'idle' BEGIN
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

