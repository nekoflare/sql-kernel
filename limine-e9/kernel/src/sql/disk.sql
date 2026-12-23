-- The shell's tables, on a disk.
--
-- What is on the disk is what was typed: every statement that changed a table
-- is a record of one sector, and starting is typing them all again. A sector
-- is written whole or not at all, so what was cut short was never said.
--
-- Record 0 says that the disk is one of these. A record counts if its number
-- is its sector's and its generation is record 0's: when the last table is
-- dropped a new generation begins, and all there was is void at once.
--
-- The disk is the first one of the first ATA controller, by its ports. It is
-- not written to before CREATE DATABASE, nor by that if there is anything in
-- the first 256 sectors: other people's disks are not blank.

-- --------------------------------------------------------------- sectors ---

CREATE TABLE word (i INT, value INT);          -- a sector, 16 bits a row
CREATE TABLE status (value INT);               -- the drive's, after waiting
CREATE TABLE record (lba INT, seq INT, text TEXT);         -- to be written

-- Where a record has what, in words: 'SQ', 1 for this layout, the generation
-- and the number in two words each, the length of the text and a checksum,
-- and from word 8 the text, a character each.

-- Which drive is there, if any. No drive reads as 0 or as 255.
CREATE TRIGGER identify AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'boot' BEGIN
  DELETE FROM word; DELETE FROM status;
  INSERT INTO io_8_write (port, value) VALUES (1014, 2), (502, 224);
  INSERT INTO status SELECT value FROM io_8_read WHERE port = 503;
  UPDATE disk SET present = 1
    WHERE (SELECT value FROM status) NOT IN (0, 255);
  DELETE FROM status;
  INSERT INTO io_8_write (port, value)
    SELECT 498 + n.i, 0 FROM n, disk WHERE n.i < 4 AND disk.present = 1;
  INSERT INTO io_8_write (port, value) SELECT 503, 236 FROM disk WHERE present = 1;
  INSERT INTO status SELECT value FROM io_8_read, disk
    WHERE port = 503 AND wait = 2000 AND disk.present = 1
      AND value & 128 = 0 AND value & 9 <> 0;
  -- What isn't a disk (a CD drive) says so by failing.
  UPDATE disk SET present = 0
    WHERE coalesce((SELECT value FROM status), 1) & 1 = 1;
  INSERT INTO word SELECT n.i, io_16_read.value
    FROM disk JOIN n ON n.i < 256 JOIN io_16_read ON port = 496
    WHERE disk.present = 1;
  UPDATE disk SET
      sectors = (SELECT value FROM word WHERE i = 60) +
                (SELECT value FROM word WHERE i = 61) * 65536
    WHERE present = 1;
  UPDATE disk SET lba = 0;
  UPDATE sh SET mode = CASE (SELECT present FROM disk)
    WHEN 1 THEN 'find' ELSE 'settle' END;
END;

-- Reads disk.lba. Without an answer `word` stays empty.
CREATE TRIGGER read_sector AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) IN ('find', 'blank', 'replay') BEGIN
  DELETE FROM word; DELETE FROM status;
  INSERT INTO status SELECT value FROM io_8_read
    WHERE port = 503 AND wait = 5000 AND value & 128 = 0;
  INSERT INTO io_8_write (port, value) SELECT 502, 224 | (lba >> 24 & 15) FROM disk;
  INSERT INTO io_8_write (port, value) VALUES (498, 1);
  INSERT INTO io_8_write (port, value) SELECT 499, lba & 255 FROM disk;
  INSERT INTO io_8_write (port, value) SELECT 500, lba >> 8 & 255 FROM disk;
  INSERT INTO io_8_write (port, value) SELECT 501, lba >> 16 & 255 FROM disk;
  INSERT INTO io_8_write (port, value) VALUES (503, 32);
  DELETE FROM status;
  INSERT INTO status SELECT value FROM io_8_read
    WHERE port = 503 AND wait = 5000 AND value & 128 = 0 AND value & 41 <> 0;
  INSERT INTO word SELECT n.i, io_16_read.value
    FROM status JOIN n ON n.i < 256 JOIN io_16_read ON port = 496
    WHERE status.value & 33 = 0;
  -- What of a record can be told by itself.
  UPDATE disk SET
      kind = CASE
        WHEN lba >= sectors THEN 'beyond'          -- the disk is full
        WHEN (SELECT count(*) FROM word) = 0 THEN 'unread'
        WHEN (SELECT count(*) FROM word WHERE value <> 0) = 0 THEN 'blank'
        WHEN (SELECT value FROM word WHERE i = 0) <> 20819
          OR (SELECT value FROM word WHERE i = 1) <> 1 THEN 'foreign'
        WHEN (SELECT value FROM word WHERE i = 4) +
             (SELECT value FROM word WHERE i = 5) * 65536 <> lba THEN 'foreign'
        WHEN (SELECT sum(value * (i + 1)) % 65521 FROM word WHERE i <> 7) <>
             (SELECT value FROM word WHERE i = 7)
          OR (SELECT value FROM word WHERE i = 6) > 200 THEN 'damaged'
        ELSE 'record' END,
      found = (SELECT value FROM word WHERE i = 2) +
              (SELECT value FROM word WHERE i = 3) * 65536;
END;

-- --------------------------------------------------------------- reading ---

CREATE TRIGGER find AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'find' BEGIN
  INSERT INTO out SELECT 0, 0, 'a disk of ' || CAST(sectors / 2048 AS TEXT) ||
      ' MB, ' || CASE kind WHEN 'record' THEN 'with a database'
        WHEN 'blank' THEN 'blank. CREATE DATABASE keeps your tables on it.'
        WHEN 'unread' THEN 'that can''t be read'
        ELSE 'with something else on it, which stays as it is' END, 8421504
    FROM disk;
  UPDATE disk SET ready = 1, made = found, seq = 0, lba = 1
    WHERE kind = 'record';
  UPDATE sh SET mode = CASE (SELECT ready FROM disk)
    WHEN 1 THEN 'replay' ELSE 'settle' END;
END;

-- The next record is typed, or it was the last.
CREATE TRIGGER replay AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'replay' BEGIN
  -- After what can't be read there may be more: nothing is written over it.
  UPDATE disk SET ready = 0
    WHERE kind = 'unread' OR (kind = 'damaged' AND found = made);
  INSERT INTO out
    SELECT 0, 0, 'statement ' || CAST(lba AS TEXT) || ' is ' || kind ||
      ': this is what came before it, and nothing more will be written', 16733525
    FROM disk WHERE ready = 0;
  INSERT INTO out
    SELECT 0, 0, CAST(seq AS TEXT) || CASE seq WHEN 1 THEN ' statement' ELSE
      ' statements' END || ' said again', 8421504
    FROM disk WHERE ready = 1 AND NOT (kind = 'record' AND found = made);

  DELETE FROM sh;
  INSERT INTO sh (mode, quiet, line, state, item, tuple, keys, agg, d, x, done)
    WITH RECURSIVE walk(i, text) AS (
      SELECT 8, ''
      UNION ALL
      SELECT w.i + 1, w.text || glyph.ch
      FROM walk w JOIN word ON word.i = w.i JOIN glyph ON glyph.code = word.value
      WHERE w.i < 8 + (SELECT value FROM word WHERE i = 6)
    )
    SELECT 'lex', 1, walk.text || ' ', 'start', 0, 0, 0, 0, 0, 0, 0
    FROM walk, disk
    WHERE disk.ready = 1 AND disk.kind = 'record' AND disk.found = disk.made
    ORDER BY walk.i DESC LIMIT 1;
  UPDATE disk SET seq = lba, lba = lba + 1
    WHERE (SELECT count(*) FROM sh) = 1;
  INSERT INTO sh (mode, quiet)
    SELECT 'settle', 0 FROM disk WHERE (SELECT count(*) FROM sh) = 0;
END;

-- CREATE DATABASE: a sector each step, all of them blank.
CREATE TRIGGER blank AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'blank' BEGIN
  UPDATE sh SET error = CASE
      WHEN (SELECT kind FROM disk) = 'unread' THEN 'the disk can''t be read'
      ELSE 'there is something on that disk: it has to be blank' END
    WHERE (SELECT kind FROM disk) <> 'blank';
  UPDATE disk SET lba = lba + 1;
  UPDATE disk SET ready = 1, fresh = 1, seq = 0,
      made = (SELECT boot_time FROM boot_info) & 4294967295
    WHERE lba = 256 AND kind = 'blank';
  UPDATE sh SET mode = 'settle' WHERE (SELECT ready FROM disk) = 1;
  INSERT INTO out SELECT 0, 0, 'what you make from now on is on the disk', 8421504
    FROM disk WHERE ready = 1 AND (SELECT count(*) FROM journal) = 0;
  INSERT INTO out SELECT 0, 0, 'what you have made, and make from now on, is on the disk', 8421504
    FROM disk WHERE ready = 1 AND (SELECT count(*) FROM journal) > 0;
END;

-- --------------------------------------------------------------- writing ---

-- A statement is done, or there was nothing to do.
CREATE TRIGGER settle AFTER INSERT ON interrupt
WHEN (SELECT mode FROM sh) = 'settle' BEGIN
  UPDATE sh SET mode = CASE
    WHEN quiet = 1 THEN 'replay'
    WHEN (SELECT ready FROM disk) = 1 AND
         (SELECT count(*) FROM journal) + (SELECT fresh FROM disk) > 0
      THEN 'write'
    ELSE 'idle' END;
  UPDATE input SET dirty = 1;
END;

-- Then, too: a program that said SLEEP does, and who can go on is woken.
CREATE TRIGGER wake AFTER INSERT ON interrupt
WHEN (SELECT mode FROM sh) = 'idle' BEGIN
  UPDATE process SET state = 'SLEEP',
      wake = (SELECT tick FROM clock) + (SELECT nap FROM sh)
    WHERE pid = (SELECT pid FROM sh) AND (SELECT nap FROM sh) > 0
      AND state = 'READY';
  UPDATE sh SET nap = NULL, pid = NULL;
  UPDATE run SET alive = 0;
  UPDATE run SET alive = 1 FROM process p WHERE p.pid = run.pid;
  DELETE FROM run WHERE alive = 0;
  UPDATE process SET state = 'READY'
    WHERE state = 'WAITING' AND name = 'SHELL'
      AND (SELECT count(*) FROM said) = 1;
  UPDATE process SET state = 'READY' FROM run r
    WHERE process.state = 'WAITING' AND r.pid = process.pid
      AND r.turn = (SELECT min(turn) FROM run)
      AND (SELECT count(*) FROM said) = 0;
END;

-- One record a step: first that there is a database, then what was said.
CREATE TRIGGER write AFTER INSERT ON interrupt
WHEN (SELECT mode FROM step) = 'write' BEGIN
  DELETE FROM record; DELETE FROM word; DELETE FROM status;
  INSERT INTO record SELECT 0, 0, 'SQL-OS' FROM disk WHERE fresh = 1;
  INSERT INTO record SELECT d.seq + 1, d.seq + 1, j.text FROM disk d, journal j
    WHERE d.fresh = 0 AND j.id = (SELECT min(id) FROM journal);

  INSERT INTO word SELECT i, 0 FROM n WHERE i < 256;
  UPDATE word SET value = glyph.code FROM glyph
    WHERE word.i BETWEEN 8 AND 7 + (SELECT length(text) FROM record)
      AND glyph.ch = substr((SELECT text FROM record), word.i - 7, 1);
  UPDATE word SET value = CASE i
      WHEN 0 THEN 20819 WHEN 1 THEN 1
      WHEN 2 THEN (SELECT made FROM disk) & 65535
      WHEN 3 THEN (SELECT made FROM disk) >> 16
      WHEN 4 THEN (SELECT seq FROM record) & 65535
      WHEN 5 THEN (SELECT seq FROM record) >> 16
      WHEN 6 THEN (SELECT length(text) FROM record) ELSE 0 END
    WHERE i < 8;
  UPDATE word SET value = (SELECT sum(value * (i + 1)) % 65521 FROM word)
    WHERE i = 7;

  INSERT INTO status SELECT value FROM io_8_read
    WHERE port = 503 AND wait = 5000 AND value & 128 = 0;
  INSERT INTO io_8_write (port, value) SELECT 502, 224 | (lba >> 24 & 15) FROM record;
  INSERT INTO io_8_write (port, value) VALUES (498, 1);
  INSERT INTO io_8_write (port, value) SELECT 499, lba & 255 FROM record;
  INSERT INTO io_8_write (port, value) SELECT 500, lba >> 8 & 255 FROM record;
  INSERT INTO io_8_write (port, value) SELECT 501, lba >> 16 & 255 FROM record;
  INSERT INTO io_8_write (port, value)
    SELECT 503, 48 FROM record, disk WHERE record.lba < disk.sectors;
  DELETE FROM status;
  INSERT INTO status SELECT value FROM io_8_read
    WHERE port = 503 AND wait = 5000 AND value & 128 = 0 AND value & 41 <> 0;
  INSERT INTO io_16_write (port, value)
    SELECT 496, word.value FROM status JOIN word ON status.value & 33 = 0
    ORDER BY word.i;
  -- Written is what is written when the drive's cache is, too.
  DELETE FROM status WHERE value & 33 <> 0;
  UPDATE status SET value = (SELECT value FROM io_8_read
    WHERE port = 503 AND wait = 5000 AND value & 128 = 0);
  INSERT INTO io_8_write (port, value)
    SELECT 503, 231 FROM status WHERE value & 33 = 0;
  UPDATE status SET value = (SELECT value FROM io_8_read
      WHERE port = 503 AND wait = 30000 AND value & 128 = 0)
    WHERE value & 33 = 0;

  UPDATE disk SET ready = 0
    WHERE coalesce((SELECT value & 33 FROM status), 1) <> 0;
  UPDATE sh SET error =
      'the disk didn''t take that: from here on it is in memory only'
    WHERE (SELECT ready FROM disk) = 0;
  DELETE FROM journal WHERE id = (SELECT min(id) FROM journal)
    AND (SELECT ready FROM disk) = 1 AND (SELECT fresh FROM disk) = 0;
  UPDATE disk SET seq = (SELECT seq FROM record), fresh = 0 WHERE ready = 1;
  UPDATE sh SET mode = 'settle';
END;
