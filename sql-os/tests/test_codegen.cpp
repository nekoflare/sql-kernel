// Codegen tests: the refusal messages are the compiler's contract, every
// emitted unit must compile freestanding with -Werror, and hosted binaries
// must produce the expected rows — the SQL runs as compiled code, never
// through an interpreter.
//
// Execution tests shell out to g++ (the project's stated toolchain) and run
// the result; generated sources, objects and binaries live in $TMPDIR.

#include "test_harness.hpp"

#include <sys/stat.h>
#include <sys/types.h>

#include <csignal>
#include <cstdlib>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#include "sqlos/codegen.hpp"
#include "sqlos/validate.hpp"

#ifndef SQLOS_TEST_ROOT
#define SQLOS_TEST_ROOT "."
#endif

namespace {

// --- pipeline ---------------------------------------------------------------

struct EmitOutcome {
  bool validated = false;
  bool generated = false;
  std::string validation_errors;  // non-empty when the validator rejected
  std::string message;            // first codegen refusal
  sqlos::SourcePos pos;
  std::string code;
};

EmitOutcome emit_program(const std::string& src) {
  EmitOutcome out;
  std::vector<sql::Statement> statements;
  try {
    statements = sql::Parser(src).parse_all();
  } catch (const sql::ParseError& e) {
    out.validation_errors = std::string("parse error: ") + e.what();
    return out;
  }
  const std::vector<sqlos::SourcePos> positions =
      sqlos::statement_positions(src);
  const sqlos::ValidationResult v = sqlos::validate(statements, positions);
  if (!v.ok()) {
    for (const sqlos::Issue& issue : v.issues) {
      if (!out.validation_errors.empty()) out.validation_errors += "; ";
      out.validation_errors += sqlos::format_issue(issue);
    }
    return out;
  }
  out.validated = true;
  const sqlos::CodegenResult c = sqlos::generate(statements, positions);
  if (!c.ok()) {
    out.message = c.errors.empty() ? "<no error>" : c.errors[0].message;
    out.pos = c.errors.empty() ? sqlos::SourcePos{} : c.errors[0].pos;
    return out;
  }
  out.generated = true;
  out.code = c.code;
  return out;
}

// --- toolchain --------------------------------------------------------------

std::string temp_dir() {
  static const std::string dir = [] {
    const char* tmp = std::getenv("TMPDIR");
    const std::string base = (tmp != nullptr && *tmp != '\0') ? tmp : "/tmp";
    const std::string d = base + "/sqlos_codegen_tests";
    (void)::mkdir(d.c_str(), 0755);
    return d;
  }();
  return dir;
}

std::string shell_quote(const std::string& s) {
  std::string out = "'";
  for (char c : s) {
    if (c == '\'') {
      out += "'\\''";
    } else {
      out += c;
    }
  }
  out += "'";
  return out;
}

bool write_file(const std::string& path, const std::string& content) {
  std::ofstream f(path, std::ios::binary);
  if (!f) return false;
  f << content;
  return static_cast<bool>(f);
}

std::string read_file(const std::string& path) {
  std::ifstream f(path, std::ios::binary);
  std::ostringstream ss;
  ss << f.rdbuf();
  return ss.str();
}

// Runs `cmd`, capturing all output into the returned log; true when the
// command exits 0.
bool run_cmd(const std::string& cmd, const std::string& log_path) {
  const std::string full =
      "{ " + cmd + "; } > " + shell_quote(log_path) + " 2>&1";
  const int status = std::system(full.c_str());
  return status == 0;
}

std::string include_dir() { return std::string(SQLOS_TEST_ROOT) + "/include"; }
std::string driver_path() {
  return std::string(SQLOS_TEST_ROOT) + "/tests/codegen_driver.cpp";
}

// --- shared failure reporting ----------------------------------------------

void report_validation_failure(const char* file, int line, const std::string& src,
                               const EmitOutcome& o) {
  ::testing::report_failure(
      file, line, std::string("expected valid input, got: ") +
                      o.validation_errors + "\n  in: " + src);
}

void report_refusal_failure(const char* file, int line, const std::string& src) {
  ::testing::report_failure(
      file, line,
      std::string("expected refusal, but codegen succeeded\n  in: ") + src);
}

std::string compile_log(const std::string& name, const std::string& cmd) {
  const std::string log = temp_dir() + "/" + name + ".build.log";
  if (run_cmd(cmd, log)) return std::string();
  const std::string text = read_file(log);
  return text.empty() ? std::string("<no compiler output>") : text;
}

// Freestanding object build of a generated unit. Returns the compiler log
// ("" on success): generated code must be warning-free under -Werror.
std::string build_freestanding(const std::string& gen_path,
                               const std::string& name) {
  const std::string cmd =
      "g++ -std=c++17 -ffreestanding -Wall -Wextra -Werror -I " +
      shell_quote(include_dir()) + " -c " + shell_quote(gen_path) + " -o " +
      shell_quote(temp_dir() + "/" + name + ".o");
  return compile_log(name, cmd);
}

// Hosted build: generated unit + test driver, runnable on this machine.
// Returns the compiler log ("" on success).
std::string build_hosted(const std::string& gen_path,
                         const std::string& name) {
  const std::string cmd =
      "g++ -std=c++17 -DSQLOS_HOSTED -Wall -Wextra -Werror -I " +
      shell_quote(include_dir()) + " " + shell_quote(gen_path) + " " +
      shell_quote(driver_path()) + " -o " +
      shell_quote(temp_dir() + "/" + name + ".prog");
  return compile_log(name, cmd);
}

// Runs a hosted binary; returns its stdout with trailing newlines removed.
// `in_value` seeds the hosted port-read hook (SQLOS_IN_VALUE); `keys`
// pre-queues scancodes on the emulated PS/2 controller (SQLOS_KEYS); with
// `show_headers` the driver installs the column-header callback too.
std::string run_program(const std::string& name,
                        const std::string& in_value = "",
                        bool show_headers = false,
                        const std::string& keys = "") {
  const std::string prog = temp_dir() + "/" + name + ".prog";
  const std::string out = temp_dir() + "/" + name + ".out";
  std::string cmd;
  if (show_headers) {
    cmd += "SQLOS_SHOW_HEADERS=1 ";
  }
  if (!in_value.empty()) {
    cmd += "SQLOS_IN_VALUE=" + shell_quote(in_value) + " ";
  }
  if (!keys.empty()) {
    cmd += "SQLOS_KEYS=" + shell_quote(keys) + " ";
  }
  cmd += shell_quote(prog);
  (void)run_cmd(cmd + " > " + shell_quote(out), temp_dir() + "/" + name + ".run.log");
  std::string text = read_file(out);
  while (!text.empty() && text.back() == '\n') text.pop_back();
  return text;
}

const char* kSchema =
    "CREATE TABLE users (id INT, name TEXT, age INT, active BOOL);"
    "CREATE TABLE orders (id INT, user_id INT, total REAL);"
    "CREATE TABLE nodes (id INT, parent INT, depth INT);";

// The keyboard poll, byte-for-byte what the boot program runs: a bounded
// worklist over io_8_read that steps the PS/2 controller — status port 0x64
// (bit0 = a byte waits, bit5 = a mouse byte, drained and discarded either
// way) is the scan's readiness test, data port 0x60 the byte itself. The
// `wait = ms` parameter is what makes it a poll: the read keeps re-reading
// the port while the readiness test holds false, and a budget spent with no
// byte to show for it yields no row — which is what ends the walk, with or
// without keys. One row per keystroke, so the 1024-row worklist cap is
// never reached.
const char* kKeyboardPoll =
    "WITH RECURSIVE typed(n, code) AS ("
    "  SELECT 0, (SELECT value FROM io_8_read"
    "              WHERE port = 96 AND wait = 3000"
    "                AND ((SELECT value FROM io_8_read WHERE port = 100)"
    "                     & 33) = 1)"
    "  UNION ALL"
    "  SELECT n + 1,"
    "         (SELECT value FROM io_8_read"
    "           WHERE port = 96 AND wait = 1000"
    "             AND ((SELECT value FROM io_8_read WHERE port = 100)"
    "                  & 33) = 1)"
    "  FROM typed"
    "  WHERE n < 64 AND code IS NOT NULL"
    ") SELECT code AS keycode FROM typed WHERE code IS NOT NULL;";

}  // namespace

// ---------------------------------------------------------------------------
// Macros: refusal contract, freestanding compilation, hosted execution.
// ---------------------------------------------------------------------------

// Input must validate (a rejection is a parity bug) and be refused with a
// message containing `needle`.
#define CHECK_REFUSED(src, needle)                                             \
  do {                                                                         \
    ++::testing::check_count();                                                \
    const EmitOutcome o_ = emit_program(src);                                  \
    if (!o_.validated) {                                                       \
      report_validation_failure(__FILE__, __LINE__, (src), o_);                \
    } else if (o_.generated) {                                                 \
      report_refusal_failure(__FILE__, __LINE__, (src));                       \
    } else if (o_.message.find(needle) == std::string::npos) {                 \
      ::testing::report_failure(                                               \
          __FILE__, __LINE__,                                                  \
          std::string("expected refusal containing \"") + (needle) +           \
              "\", got \"" + o_.message + "\"\n  in: " + (src));               \
    }                                                                          \
  } while (0)

// Input must generate and compile as a freestanding unit without warnings.
#define CHECK_COMPILES(src, name)                                              \
  do {                                                                         \
    ++::testing::check_count();                                                \
    const EmitOutcome o_ = emit_program(src);                                  \
    if (!o_.validated) {                                                       \
      report_validation_failure(__FILE__, __LINE__, (src), o_);                \
    } else if (!o_.generated) {                                                \
      ::testing::report_failure(__FILE__, __LINE__,                           \
                                std::string("unexpected refusal: ") +          \
                                    o_.message + "\n  in: " + (src));          \
    } else {                                                                   \
      const std::string gen_ = temp_dir() + "/" + (name) + ".gen.cpp";         \
      if (!write_file(gen_, o_.code)) {                                        \
        ::testing::report_failure(__FILE__, __LINE__,                          \
                                  "cannot write " + gen_);                     \
      } else {                                                                 \
        const std::string log_ = build_freestanding(gen_, name);               \
        if (!log_.empty()) {                                                   \
          ::testing::report_failure(__FILE__, __LINE__,                        \
                                    std::string("freestanding compile failed "  \
                                                "for " #name ":\n") +          \
                                        log_);                                 \
        }                                                                      \
      }                                                                        \
    }                                                                          \
  } while (0)

// Full path: generate, build hosted, run, compare stdout (trailing newlines
// stripped on both sides). `in_value` may be "" to leave the port-read hook
// at its default. `show_headers` makes the driver install the column-header
// callback, so each result set announces itself as "H col|col". `keys`
// pre-queues scancodes on the emulated PS/2 controller.
void check_runs(const char* file, int line, const std::string& src,
                const std::string& name, const std::string& expected,
                const std::string& in_value, bool show_headers,
                const std::string& keys = "") {
  const EmitOutcome o_ = emit_program(src);
  if (!o_.validated) {
    report_validation_failure(file, line, src, o_);
    return;
  }
  if (!o_.generated) {
    ::testing::report_failure(file, line,
                              std::string("unexpected refusal: ") + o_.message +
                                  "\n  in: " + src);
    return;
  }
  const std::string gen_ = temp_dir() + "/" + name + ".gen.cpp";
  if (!write_file(gen_, o_.code)) {
    ::testing::report_failure(file, line, "cannot write " + gen_);
    return;
  }
  const std::string log_ = build_hosted(gen_, name);
  if (!log_.empty()) {
    ::testing::report_failure(file, line,
                              "hosted compile failed for " + name + ":\n" + log_);
    return;
  }
  const std::string got_ = run_program(name, in_value, show_headers, keys);
  std::string want_ = expected;
  while (!want_.empty() && want_.back() == '\n') want_.pop_back();
  if (got_ != want_) {
    ::testing::report_failure(
        file, line,
        "program " + name + " output mismatch:\n  expected \"" + want_ +
            "\"\n  got: \"" + got_ + "\"");
  }
}

#define CHECK_RUNS(src, name, expected, in_value)                              \
  do {                                                                         \
    ++::testing::check_count();                                                \
    check_runs(__FILE__, __LINE__, (src), (name), (expected), (in_value),      \
               false);                                                         \
  } while (0)

// Like CHECK_RUNS, but the scancode stream in `keys` (comma-separated,
// decimal or 0x-prefixed) is pre-queued on the emulated PS/2 controller.
#define CHECK_RUNS_KEYS(src, name, expected, keys)                             \
  do {                                                                         \
    ++::testing::check_count();                                                \
    check_runs(__FILE__, __LINE__, (src), (name), (expected), "", false,       \
               (keys));                                                        \
  } while (0)

// Full path expecting a trap: the hosted binary must die on SIGILL
// (sqlos::trap() -> __builtin_trap()) — the standard SQL error for a
// multi-row scalar subquery, taken through the project's defined-failure
// channel. A clean exit or any other death is a failure.
void check_dies(const char* file, int line, const std::string& src,
                const std::string& name) {
  const EmitOutcome o_ = emit_program(src);
  if (!o_.validated) {
    report_validation_failure(file, line, src, o_);
    return;
  }
  if (!o_.generated) {
    ::testing::report_failure(file, line,
                              std::string("unexpected refusal: ") + o_.message +
                                  "\n  in: " + src);
    return;
  }
  const std::string gen_ = temp_dir() + "/" + name + ".gen.cpp";
  if (!write_file(gen_, o_.code)) {
    ::testing::report_failure(file, line, "cannot write " + gen_);
    return;
  }
  const std::string log_ = build_hosted(gen_, name);
  if (!log_.empty()) {
    ::testing::report_failure(file, line,
                              std::string("hosted compile failed for " ) +
                                  name + ":\n" + log_);
    return;
  }
  const std::string prog = temp_dir() + "/" + name + ".prog";
  const std::string out = temp_dir() + "/" + name + ".out";
  const int status = std::system(
      ("{ " + shell_quote(prog) + " > " + shell_quote(out) +
       "; } 2>&1")
          .c_str());
  if (status == 0) {
    ::testing::report_failure(file, line,
                              "expected trap, but " + name +
                                  " exited 0\n  in: " + src);
  } else if ((status & 0x7f) != SIGILL &&
             (status >> 8) != 128 + SIGILL) {
    // system() goes through a shell: a SIGILL death arrives either raw or
    // translated to exit code 128 + signal.
    ::testing::report_failure(
        file, line,
        "expected SIGILL from trap() in " + name + ", got wait status " +
            std::to_string(status) + "\n  in: " + src);
  }
}

#define CHECK_DIES(src, name)                                                  \
  do {                                                                         \
    ++::testing::check_count();                                                \
    check_dies(__FILE__, __LINE__, (src), (name));                             \
  } while (0)

// ---------------------------------------------------------------------------
// Generation structure
// ---------------------------------------------------------------------------

TEST(generate_structure) {
  const EmitOutcome o =
      emit_program(std::string(kSchema) + "SELECT id FROM users WHERE id = 1;");
  CHECK(o.validated);
  CHECK(o.generated);
  if (o.generated) {
    CHECK(o.code.find("#include \"sqlos/runtime/sqlos_runtime.hpp\"") !=
          std::string::npos);
    CHECK(o.code.find("extern \"C\" void sqlos_program") != std::string::npos);
    CHECK(o.code.find("sqlos::v_eq") != std::string::npos);
  }
}

// ---------------------------------------------------------------------------
// Refusal contract
// ---------------------------------------------------------------------------

TEST(refusals_select) {
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT * FROM users u LEFT JOIN orders o "
                    "ON u.id = o.user_id;",
                "not yet compiled: LEFT JOIN");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT total FROM users JOIN orders USING (id);",
                "not yet compiled: JOIN ... USING");
  CHECK_REFUSED("SELECT a.value FROM memory a, phys b "
                "WHERE a.address = 8 AND b.address = 8;",
                "not yet compiled: JOIN of two hardware tables");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT id FROM users WHERE count(id) > 1;",
                "not yet compiled: aggregate function 'count' outside");
  CHECK_REFUSED(std::string(kSchema) + "SELECT count(DISTINCT id) FROM users;",
                "not yet compiled: DISTINCT in an aggregate");
  CHECK_REFUSED(std::string(kSchema) + "SELECT id, count(*) FROM users;",
                "not yet compiled: column 'id' next to an aggregate");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT id AS k FROM users ORDER BY k + 1;",
                "not yet compiled: ORDER BY expression over the output");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT id, count(*) FROM users GROUP BY age;",
                "not yet compiled: column 'id' next to an aggregate");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT age AS a FROM users GROUP BY age HAVING a > 1;",
                "not yet compiled: HAVING over the output column 'a'");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT count(*) FROM users GROUP BY 1;",
                "not yet compiled: aggregate function in GROUP BY");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT id FROM users WHERE row_number() OVER () = 1;",
                "not yet compiled: row_number() outside a select list");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT row_number() OVER (ORDER BY id) FROM users;",
                "not yet compiled: window function");
  CHECK_REFUSED(std::string(kSchema) + "SELECT DISTINCT age FROM users;",
                "not yet compiled: DISTINCT");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT id FROM users UNION SELECT id FROM orders;",
                "not yet compiled: set operation UNION");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT count(id) OVER (ORDER BY id) FROM users;",
                "not yet compiled: window function");
}

TEST(refusals_expression) {
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT id FROM users WHERE EXISTS (SELECT 1 FROM orders);",
                "not yet compiled: EXISTS");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT id FROM users WHERE id IN (SELECT id FROM orders);",
                "not yet compiled: IN (subquery)");
  CHECK_REFUSED(std::string(kSchema) + "SELECT id FROM users WHERE id = ?;",
                "not yet compiled: bind parameter");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT id FROM users WHERE name GLOB 'a*';",
                "not yet compiled: GLOB");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT id FROM users WHERE name COLLATE NOCASE = 'x';",
                "not yet compiled: COLLATE");
  CHECK_REFUSED(std::string(kSchema) + "INSERT INTO users (id) VALUES (DEFAULT);",
                "not yet compiled: DEFAULT");
}

TEST(refusals_dml) {
  CHECK_REFUSED(
      std::string(kSchema) + "INSERT INTO users (id) VALUES (1) RETURNING id;",
      "not yet compiled: RETURNING");
  CHECK_REFUSED(std::string(kSchema) +
                    "DELETE FROM users WHERE id = 1 RETURNING id;",
                "not yet compiled: RETURNING");
  CHECK_REFUSED(std::string(kSchema) +
                    "INSERT INTO users (id) VALUES (1) "
                    "ON CONFLICT (id) DO NOTHING;",
                "not yet compiled: ON CONFLICT");
  CHECK_REFUSED(std::string(kSchema) + "INSERT OR IGNORE INTO users (id) VALUES (1);",
                "not yet compiled: INSERT OR IGNORE");
  CHECK_REFUSED(std::string(kSchema) +
                    "UPDATE users SET age = 1 FROM orders, nodes;",
                "not yet compiled: UPDATE ... FROM with anything but one");
  CHECK_REFUSED(std::string(kSchema) +
                    "UPDATE users SET age = u.age FROM users u;",
                "not yet compiled: UPDATE ... FROM the same table");
  CHECK_REFUSED(std::string(kSchema) +
                    "WITH c AS (SELECT 1) INSERT INTO users (id) SELECT 1;",
                "not yet compiled: non-recursive CTE 'c'");
  CHECK_REFUSED(std::string(kSchema) +
                    "CREATE TRIGGER t AFTER INSERT ON users BEGIN "
                    "DELETE FROM orders; END;",
                "not yet compiled: trigger on table 'users'");
  CHECK_REFUSED(std::string(kSchema) + "INSERT INTO memory DEFAULT VALUES;",
                "not yet compiled: DEFAULT VALUES on system tables");
}

TEST(refusals_ddl) {
  CHECK_REFUSED(std::string(kSchema) +
                    "CREATE TABLE tt AS SELECT DISTINCT age FROM users;",
                "not yet compiled: DISTINCT");
  CHECK_REFUSED(std::string(kSchema) +
                    "CREATE TABLE tt AS WITH d AS (SELECT 1) SELECT 1;",
                "not yet compiled: nested WITH clause");
  CHECK_REFUSED(
      std::string(kSchema) + "CREATE VIEW v AS SELECT id FROM users;"
                             "SELECT * FROM v;",
      "not yet compiled: SELECT from view 'v'");
}

TEST(refusals_cte_hardware) {
  CHECK_REFUSED(std::string(kSchema) +
                    "WITH c AS (SELECT id FROM users) SELECT * FROM c;",
                "not yet compiled: non-recursive CTE 'c'");
  CHECK_REFUSED(
      std::string(kSchema) +
          "WITH RECURSIVE c1(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c1 "
          "WHERE n < 3), c2(m) AS (SELECT 1) SELECT * FROM c1;",
      "not yet compiled: multiple CTEs");
  CHECK_REFUSED(
      std::string(kSchema) +
          "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL "
          "SELECT o.id FROM c, (SELECT id FROM orders) o) SELECT * FROM c;",
      "not yet compiled: subquery in FROM");
  // A limit on the recursion as a whole must not be dropped.
  CHECK_REFUSED("WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL "
                "SELECT n + 1 FROM c LIMIT 5) SELECT n FROM c;",
                "not yet compiled: LIMIT on a recursive CTE");
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT y FROM (SELECT id AS y FROM users);",
                "not yet compiled: subquery in FROM");
  CHECK_REFUSED("SELECT value FROM io_8_read WHERE port = value;",
                "not yet compiled: io read tables support only WHERE port");
  CHECK_REFUSED("SELECT value FROM memory WHERE address IN (1, 2);",
                "not yet compiled: memory tables support only WHERE address");
  CHECK_REFUSED("UPDATE memory SET value = 1 WHERE address BETWEEN 0 AND 9;",
                "not yet compiled: UPDATE on memory supports only WHERE "
                "address");
  // phys rows are 8-aligned qwords: no BETWEEN form exists for them.
  CHECK_REFUSED("SELECT value FROM phys WHERE address BETWEEN 0 AND 16;",
                "not yet compiled: phys tables support only WHERE address");
  CHECK_REFUSED("UPDATE phys SET value = 1 WHERE address BETWEEN 0 AND 8;",
                "not yet compiled: UPDATE on phys supports only WHERE "
                "address");
  CHECK_REFUSED("BEGIN;", "not yet compiled: transaction control");
}

TEST(refusal_position) {
  // The refusal is reported at the statement that could not be compiled.
  const EmitOutcome o = emit_program(
      "SELECT 1;\nCREATE TABLE t1 (a INT);\nSELECT DISTINCT a FROM t1;");
  CHECK(o.validated);
  CHECK(!o.generated);
  CHECK_EQ(o.message, std::string("not yet compiled: DISTINCT"));
  CHECK_EQ(o.pos.line, std::size_t{3});
  CHECK_EQ(o.pos.column, std::size_t{1});

  // Inside a trigger, at the statement of its body; after one, still right.
  const EmitOutcome in = emit_program(
      "CREATE TRIGGER a AFTER INSERT ON interrupt BEGIN SELECT 1; END;\n"
      "CREATE TRIGGER b AFTER INSERT ON interrupt BEGIN\n"
      "  SELECT CASE WHEN 1 = 1 THEN 1 END;\n"
      "  SELECT DISTINCT 1;\n"
      "END;");
  CHECK_EQ(in.pos.line, std::size_t{4});
  CHECK_EQ(in.pos.column, std::size_t{3});
  const EmitOutcome after = emit_program(
      "CREATE TRIGGER a AFTER INSERT ON interrupt BEGIN\n"
      "  SELECT CASE WHEN 1 = 1 THEN 1 END; SELECT 2;\n"
      "END;\n"
      "SELECT DISTINCT 1;");
  CHECK_EQ(after.pos.line, std::size_t{4});
}

// ---------------------------------------------------------------------------
// Freestanding compilation (-ffreestanding -Werror)
// ---------------------------------------------------------------------------

TEST(compile_empty) { CHECK_COMPILES("", "empty"); }

TEST(compile_crud) {
  CHECK_COMPILES(
      std::string(kSchema) +
          "INSERT INTO users VALUES (1, 'ada', 36, TRUE);"
          "UPDATE users SET age = 37 WHERE id = 1;"
          "DELETE FROM users WHERE id = 9;"
          "SELECT id, name, age FROM users WHERE age >= 18;",
      "crud");
}

// The vm tables compile freestanding: phys goes through g_hhdm, virt_memory
// is a bare dereference (the CPU walks the tables), cr3_write is inline asm.
TEST(compile_vm) {
  CHECK_COMPILES(
      "INSERT INTO phys (address, value) VALUES (1048576, 1048579);"
      "INSERT INTO cr3_write (value) VALUES (1048576);"
      "INSERT INTO virt_memory (address, value) VALUES (4097, 65);"
      "UPDATE virt_memory SET value = 66 WHERE address = 4097;"
      "SELECT value FROM phys WHERE address = 1048576;"
      "SELECT value FROM virt_memory WHERE address = 4097;",
      "vm");
}

TEST(compile_recursion) {
  CHECK_COMPILES(
      "WITH RECURSIVE walk(n) AS ("
      "  SELECT 1 UNION ALL SELECT n + 1 FROM walk WHERE n < 100"
      ") SELECT n FROM walk WHERE n >= 98;",
      "recursion");
}

// The keyboard poll compiles freestanding: its inline scalar-subquery IIFEs
// per worklist row must be warning-free under -Werror like everything else.
TEST(compile_keyboard) { CHECK_COMPILES(kKeyboardPoll, "keyboard"); }

TEST(compile_scalar_subquery) {
  // The inline IIFE sink must be warning-free under freestanding -Werror.
  CHECK_COMPILES(
      std::string(kSchema) +
          "INSERT INTO users (id) VALUES (1), (2);"
          "SELECT (SELECT id FROM users);",
      "scalar_subquery");
  // Refusals that live behind the subquery still hold on the new path.
  CHECK_REFUSED(std::string(kSchema) +
                    "SELECT (SELECT DISTINCT id FROM users);",
                "not yet compiled: DISTINCT");
  CHECK_REFUSED(
      std::string(kSchema) +
          "SELECT id FROM users WHERE id = ANY (SELECT id FROM orders);",
      "not yet compiled: quantified comparison");
}

TEST(compile_hardware) {
  CHECK_COMPILES(
      "INSERT INTO io_8_write (port, value) VALUES (96, 7);"
      "INSERT INTO io_16_write (port, value) VALUES (97, 65535);"
      "INSERT INTO io_32_write (port, value) VALUES (98, 4000000000);"
      "INSERT INTO memory (address, value) VALUES (0, 1);"
      "UPDATE memory SET value = 2 WHERE address = 0;"
      "INSERT INTO volatile_memory (address, value) VALUES (10, 3);"
      "SELECT port, value FROM io_8_read WHERE port = 96;"
      "SELECT value FROM memory WHERE address BETWEEN 0 AND 100;",
      "hardware");
}

TEST(compile_ddl) {
  CHECK_COMPILES(
      "CREATE TABLE t (a INT, b TEXT);"
      "CREATE INDEX ix_t ON t (a);"
      "CREATE VIEW v AS SELECT a FROM t;"
      "CREATE TABLE s AS SELECT a FROM t;"
      "ALTER TABLE t RENAME TO t2;"
      "ALTER TABLE s ADD COLUMN c REAL;"
      "ALTER TABLE s DROP COLUMN c;"
      "ALTER TABLE s RENAME COLUMN a TO z;"
      "DROP INDEX ix_t;"
      "DROP TABLE t2;"
      "DROP VIEW v;"
      "DROP TABLE s;",
      "ddl");
}

// ---------------------------------------------------------------------------
// Hosted execution: the compiled binary's output is the specification.
// ---------------------------------------------------------------------------

TEST(run_crud) {
  CHECK_RUNS(
      std::string(kSchema) +
          "INSERT INTO users VALUES (1, 'ada', 36, TRUE);"
          "INSERT INTO users VALUES (2, 'bob', 25, FALSE);"
          "INSERT INTO users VALUES (3, 'cy', 41, TRUE);"
          "UPDATE users SET age = 26 WHERE id = 2;"
          "DELETE FROM users WHERE id = 3;"
          "SELECT id, name, age FROM users;",
      "crud", "1|ada|36\n2|bob|26", "");
}

TEST(run_where_filters) {
  CHECK_RUNS(
      std::string(kSchema) +
          "INSERT INTO users VALUES (1, 'ada', 36, TRUE);"
          "INSERT INTO users VALUES (2, 'bob', 25, FALSE);"
          "INSERT INTO users VALUES (3, 'cy', 41, TRUE);"
          "SELECT id FROM users WHERE active;"
          "SELECT id FROM users WHERE age BETWEEN 30 AND 40;"
          "SELECT id FROM users WHERE id IN (2, 3);",
      "filters", "1\n3\n1\n2\n3", "");
}

TEST(run_recursion) {
  CHECK_RUNS(
      "WITH RECURSIVE walk(n) AS ("
      "  SELECT 1 UNION ALL SELECT n + 1 FROM walk WHERE n < 5"
      ") SELECT n, n * n FROM walk;",
      "squares", "1|1\n2|4\n3|9\n4|16\n5|25", "");
}

TEST(run_recursion_values_anchor) {
  CHECK_RUNS(
      "WITH RECURSIVE c(n) AS ("
      "  VALUES (1) UNION ALL SELECT n + 1 FROM c WHERE n < 4"
      ") SELECT * FROM c;",
      "values_anchor", "1\n2\n3\n4", "");
}

TEST(run_recursion_outer_where) {
  CHECK_RUNS(
      "WITH RECURSIVE c(n) AS ("
      "  SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 10"
      ") SELECT n FROM c WHERE n >= 8;",
      "outer_where", "8\n9\n10", "");
}

TEST(run_hardware) {
  CHECK_RUNS(
      "INSERT INTO io_8_write (port, value) VALUES (96, 7);"
      "INSERT INTO memory (address, value) VALUES (0, 42);"
      "UPDATE memory SET value = 43 WHERE address = 0;"
      "SELECT address, value FROM memory WHERE address = 0;"
      "SELECT value FROM memory WHERE address BETWEEN 0 AND 1;"
      "SELECT port, value FROM io_8_read WHERE port = 96;"
      "SELECT port FROM io_8_read WHERE port = 96 AND value = 170;",
      "hardware", "0|43\n43\n0\n96|170\n96\nOUT 96=7 (x1)", "0xAA");
}

TEST(run_io_widths) {
  CHECK_RUNS(
      "INSERT INTO io_16_write (port, value) VALUES (97, 30057);"
      "INSERT INTO io_32_write (port, value) VALUES (98, 4000000000);"
      "INSERT INTO volatile_memory (address, value) VALUES (5, 9);"
      "UPDATE volatile_memory SET value = 7 WHERE address = 5 AND value = 9;"
      "SELECT value FROM volatile_memory WHERE address = 5;",
      "widths", "7\nOUT 98=4000000000 (x2)", "");
}

// --- PS/2 keyboard ---------------------------------------------------------
//
// The keyboard protocol lives entirely in SQL: kKeyboardPoll is a bounded
// poll loop over io_8_read. The hosted controller pre-queues its scancode
// stream from SQLOS_KEYS; the kernel polls the real i8042 the same way.
// A run that waits prints its budget back as "SLEEP <ms> (x<count>)": hosted
// sleeps cost no wall clock, so the total is the evidence that the retry
// loop actually walked.

TEST(run_keyboard_poll) {
  CHECK_RUNS_KEYS(kKeyboardPoll, "kb_poll",
                  "31\n159\n16\n144\n38\n166\nSLEEP 1000 (x1000)",
                  "31,159,16,144,38,166");
}

// With nothing queued the poll spends its whole budget and prints no keycode
// row — the property the boot capture depends on, now bounded by `wait`
// instead of by an attempt count.
TEST(run_keyboard_empty) {
  CHECK_RUNS(kKeyboardPoll, "kb_empty", "SLEEP 3000 (x3000)", "");
}

// The keyboard hook is scoped to the controller ports (0x60/0x64): while it
// is active every other port keeps the preset-value behavior, and the
// queued stream accepts 0x-prefixed scancodes too.
TEST(run_keyboard_scoped) {
  ++::testing::check_count();
  check_runs(__FILE__, __LINE__,
             std::string(kKeyboardPoll) +
                 "SELECT port, value FROM io_8_read WHERE port = 97;",
             "kb_scoped", "30\n158\n97|170\nSLEEP 1000 (x1000)", "0xAA", false,
             "0x1e,0x9e");
}

// `wait` on its own: a budget with nothing to spend it on yields no row,
// and the readiness conjunct is checked *before* the read — so a queued byte
// is taken on the first attempt (after it, the buffer the test described is
// already empty and the read would be dropped).
TEST(run_wait_timeout) {
  ++::testing::check_count();
  check_runs(__FILE__, __LINE__,
             "SELECT value FROM io_8_read WHERE port = 96 AND wait = 5"
             " AND ((SELECT value FROM io_8_read WHERE port = 100) & 1) = 1;",
             "wait_timeout", "SLEEP 5 (x5)", "", false, "");
}

TEST(run_wait_finds_key) {
  CHECK_RUNS_KEYS("SELECT value FROM io_8_read WHERE port = 96 AND wait = 3000"
                  " AND ((SELECT value FROM io_8_read WHERE port = 100)"
                  " & 1) = 1;",
                  "wait_key", "31", "31");
}

// A read with no condition to wait for is still a single attempt: waiting
// is a promise about a conjunct, and there is none here.
TEST(run_wait_without_condition) {
  CHECK_RUNS("SELECT port, value, wait FROM io_8_read WHERE port = 96"
             " AND wait = 4000;",
             "wait_bare", "96|170|4000", "0xAA");
}

// ---------------------------------------------------------------------------
// Joins, ordering, aggregates
// ---------------------------------------------------------------------------

const char* kPeople =
    "CREATE TABLE p (id INT, name TEXT, age INT);"
    "CREATE TABLE o (pid INT, item TEXT);"
    "INSERT INTO p VALUES (1, 'ada', 36), (2, 'bob', NULL), (3, 'cyd', 20);"
    "INSERT INTO o VALUES (1, 'x'), (3, 'y'), (1, 'z');";

TEST(run_join) {
  CHECK_RUNS(std::string(kPeople) +
                 "SELECT p.name, o.item FROM p JOIN o ON o.pid = p.id;"
                 "SELECT * FROM p, o WHERE pid = id AND age < 30;"
                 "SELECT a.id, b.id FROM p a CROSS JOIN p b "
                 "WHERE a.id < b.id;",
             "join", "ada|x\nada|z\ncyd|y\n3|cyd|20|3|y\n1|2\n1|3\n2|3", "");
  // A hardware table joins as the innermost loop, its address computed from
  // the rows around it, wherever it stands in FROM.
  CHECK_RUNS("INSERT INTO phys VALUES (4096, 11), (4104, 22), (4112, 33);"
             "CREATE TABLE n (i INT); INSERT INTO n VALUES (0), (1), (2);"
             "INSERT INTO phys SELECT 8192 + n.i * 8, phys.value + 1 "
             "FROM n JOIN phys ON phys.address = 4096 + n.i * 8;"
             "SELECT i, value FROM phys, n WHERE address = 8192 + i * 8;",
             "join_phys", "0|12\n1|23\n2|34", "");
}

TEST(run_recursive_join) {
  CHECK_RUNS("CREATE TABLE node (id INT, parent INT, name TEXT);"
             "INSERT INTO node VALUES (1, NULL, 'root'), (2, 1, 'usr'), "
             "(3, 2, 'bin'), (4, 1, 'etc'), (5, 9, 'lost');"
             "WITH RECURSIVE walk(id, path) AS ("
             "  SELECT id, '' FROM node WHERE parent IS NULL UNION ALL "
             "  SELECT node.id, w.path || '/' || node.name "
             "  FROM walk w JOIN node ON node.parent = w.id"
             ") SELECT path FROM walk ORDER BY path;",
             "recursive_join", "\n/etc\n/usr\n/usr/bin", "");
}

TEST(run_order_limit) {
  CHECK_RUNS(std::string(kPeople) +
                 "SELECT name, item FROM p JOIN o ON pid = id "
                 "ORDER BY name DESC, 2;"
                 "SELECT id FROM p ORDER BY age;"
                 "SELECT id FROM p ORDER BY age DESC;"
                 "SELECT id FROM p ORDER BY age DESC NULLS LAST LIMIT 2;"
                 "SELECT id AS k FROM p ORDER BY k DESC LIMIT 1 OFFSET 1;"
                 "SELECT id FROM p ORDER BY 0 - id LIMIT 1;",
             "order",
             "cyd|y\nada|x\nada|z\n3\n1\n2\n2\n1\n3\n1\n3\n2\n3", "");
  CHECK_RUNS(std::string(kPeople) +
                 "SELECT id FROM p LIMIT 1 OFFSET 1; SELECT id FROM p LIMIT 0;"
                 "SELECT id FROM p LIMIT NULL OFFSET 2;"
                 "VALUES (3), (1), (2) ORDER BY 1 LIMIT 2;",
             "limit", "2\n3\n1\n2", "");
  CHECK_DIES("SELECT 1 LIMIT 0 - 1;", "limit_negative");
  // Stable, and right on either side of every power of two.
  CHECK_RUNS("CREATE TABLE n (i INT);"
             "INSERT INTO n WITH RECURSIVE c(i) AS (SELECT 0 UNION ALL "
             "SELECT i + 1 FROM c WHERE i < 999) SELECT i * 7919 % 1000 FROM c;"
             "CREATE TABLE s AS SELECT i, i % 10 AS k FROM n ORDER BY i;"
             "CREATE TABLE t AS SELECT i, k FROM s ORDER BY k DESC;"
             "SELECT i FROM t LIMIT 3; SELECT i FROM t LIMIT 2 OFFSET 998;",
             "order_stable", "9\n19\n29\n980\n990", "");
}

TEST(run_aggregates) {
  CHECK_RUNS(std::string(kPeople) +
                 "SELECT count(*), count(age), sum(age), min(name), max(age), "
                 "avg(age), max(age) - min(age) FROM p;"
                 "SELECT count(*), sum(age) FROM p WHERE id > 9;"
                 "SELECT id FROM p WHERE age = (SELECT min(age) FROM p);"
                 "SELECT count(*), count(item) FROM p, o;",
             "aggregates", "3|2|56|ada|36|28|16\n0|NULL\n3\n9|9", "");
}

TEST(run_group_by) {
  const std::string t =
      "CREATE TABLE t (k TEXT, a INT, b INT); INSERT INTO t VALUES "
      "('x', 1, 10), ('y', 2, 20), ('x', 3, NULL), (NULL, 4, 40), "
      "('y', 2, 60), (NULL, 5, 50);";
  CHECK_RUNS(t + "SELECT k, count(*), sum(b), min(a) FROM t GROUP BY k;"
                 "SELECT upper(t.k) || '!', max(a) - 1 FROM t WHERE k IS NOT "
                 "NULL GROUP BY upper(k);"
                 "SELECT a % 2 AS odd, count(*) FROM t GROUP BY odd "
                 "ORDER BY 2 DESC, odd LIMIT 1;"
                 "SELECT a FROM t GROUP BY 1 HAVING count(b) > 1 OR a > 4 "
                 "ORDER BY sum(b);"
                 "SELECT count(*) FROM t WHERE a > 9 GROUP BY k;"
                 "SELECT count(*) FROM t HAVING count(*) > 9;"
                 "SELECT count(*) FROM t HAVING count(*) > 5;",
             "group_by",
             "x|2|10|1\ny|2|80|2\nNULL|2|90|4\nX!|2\nY!|1\n0|3\n5\n2\n6", "");
  // Into its own table, and with more groups than fit in one hash bucket.
  CHECK_RUNS(t + "INSERT INTO t SELECT k, sum(a), 0 FROM t GROUP BY k;"
                 "SELECT * FROM t WHERE b = 0;"
                 "CREATE TABLE n (i INT); INSERT INTO n WITH RECURSIVE c(i) AS "
                 "(SELECT 0 UNION ALL SELECT i + 1 FROM c WHERE i < 999) "
                 "SELECT i FROM c;"
                 "CREATE TABLE g AS SELECT i / 2 AS h, sum(i) AS s FROM n "
                 "GROUP BY i / 2;"
                 "SELECT count(*), sum(s), max(h) FROM g;",
             "group_by_self", "x|4|0\ny|4|0\nNULL|9|0\n500|499500|499", "");
}

TEST(run_row_number) {
  CHECK_RUNS("CREATE TABLE t (v INT); INSERT INTO t VALUES (3), (1), (2), (1);"
             "SELECT row_number() OVER () + 10 AS n, v FROM t WHERE v < 3 "
             "ORDER BY n DESC;"
             "SELECT row_number() OVER (), v, count(*) FROM t GROUP BY v "
             "HAVING v < 3;",
             "row_number", "13|1\n12|2\n11|1\n1|1|2\n2|2|1", "");
}

TEST(run_indexed_join) {
  // NULL joins nothing, an INT and a REAL that are equal do join, and the
  // rows come in the order a loop in a loop would give.
  CHECK_RUNS("CREATE TABLE a (i INT, s TEXT); CREATE TABLE b (r REAL, s TEXT);"
             "INSERT INTO a VALUES (1, 'x'), (NULL, 'x'), (2, 'y'), (1, NULL);"
             "INSERT INTO b VALUES (2.0, 'y'), (1.0, 'x'), (NULL, 'x'), "
             "(1.0, 'z');"
             "SELECT a.i, b.s FROM a JOIN b ON a.i = b.r;"
             "SELECT a.i, b.r FROM a JOIN b ON b.s = a.s AND a.i + 0 = b.r;"
             "UPDATE a SET s = b.s FROM b WHERE b.r = a.i; SELECT s FROM a;"
             "INSERT INTO a SELECT y.i, 'n' FROM a x JOIN a y ON y.i = x.i "
             "WHERE x.s = 'y'; SELECT count(*) FROM a;",
             "indexed_join",
             "1|x\n1|z\n2|y\n1|x\n1|z\n1|1\n2|2\nx\nx\ny\nx\n5", "");
}

TEST(run_update_from) {
  CHECK_RUNS(std::string(kPeople) +
                 "UPDATE p SET age = o.pid * 100, name = o.item FROM o "
                 "WHERE o.pid = p.id; SELECT * FROM p;",
             "update_from", "1|x|100\n2|bob|NULL\n3|y|300", "");
}

// A statement works on the tables as they were when it started.
TEST(run_statement_snapshot) {
  CHECK_RUNS("CREATE TABLE t (x INT); INSERT INTO t VALUES (1), (2);"
             "INSERT INTO t SELECT x + 10 FROM t; SELECT x FROM t;",
             "insert_self", "1\n2\n11\n12", "");
  CHECK_RUNS("CREATE TABLE t (x INT); INSERT INTO t VALUES (9), (5), (1);"
             "UPDATE t SET x = x + (SELECT max(x) FROM t); SELECT x FROM t;"
             "DELETE FROM t WHERE x > (SELECT min(x) FROM t);"
             "SELECT x FROM t;",
             "update_self", "18\n14\n10\n10", "");
}

TEST(run_power_sign) {
  CHECK_RUNS("SELECT 2 ^ 3, 2 ^ 4, (-2) ^ 3, (-2) ^ 4, 2 ^ (-3);", "power",
             "8|16|-8|16|0.125", "");
}

// ---------------------------------------------------------------------------
// Triggers
// ---------------------------------------------------------------------------

void check_interrupts(const char* file, int line, const std::string& src,
                      const std::string& name, const std::string& interrupts,
                      const std::string& expected) {
  ::setenv("SQLOS_INTERRUPTS", interrupts.c_str(), 1);
  ::setenv("SQLOS_SHOW_ARENA", "1", 1);
  check_runs(file, line, src, name, expected, "", false);
  ::unsetenv("SQLOS_INTERRUPTS");
  ::unsetenv("SQLOS_SHOW_ARENA");
}
#define CHECK_INTERRUPTS(src, name, interrupts, expected)                      \
  do {                                                                         \
    ++::testing::check_count();                                                \
    check_interrupts(__FILE__, __LINE__, (src), (name), (interrupts),          \
                     (expected));                                              \
  } while (0)

TEST(run_triggers) {
  // In the order they were created, each only when its WHEN holds; NEW is
  // the interrupt, in subqueries too, and the row is gone afterwards.
  CHECK_INTERRUPTS(
      "CREATE TABLE t (n INT); INSERT INTO t VALUES (0);"
      "CREATE TRIGGER a AFTER INSERT ON interrupt WHEN NEW.vector = 32 BEGIN "
      "  UPDATE t SET n = n + 1; END;"
      "CREATE TRIGGER b AFTER INSERT ON interrupt BEGIN "
      "  SELECT NEW.vector, n, (SELECT error + NEW.address FROM interrupt) "
      "    FROM t; END;"
      "SELECT count(*) FROM interrupt;",
      "triggers", "32,14:2:40,32", "0\n32|1|0\n14|1|42\n32|2|0\nARENA 0");
}

TEST(run_context_switch) {
  // Two processes take turns: each comes back with the registers it left.
  CHECK_INTERRUPTS(
      "CREATE TABLE process (pid INT, rip INT, runs INT);"
      "CREATE TABLE current (pid INT);"
      "INSERT INTO process VALUES (0, NULL, 0), (1, 77, 0);"
      "INSERT INTO current VALUES (0);"
      "CREATE TRIGGER s AFTER INSERT ON interrupt BEGIN "
      "  UPDATE process SET rip = cpu.rip, runs = runs + 1 FROM cpu "
      "    WHERE process.pid = (SELECT pid FROM current);"
      "  UPDATE current SET pid = (SELECT pid FROM process "
      "    ORDER BY runs, pid LIMIT 1);"
      "  UPDATE cpu SET rip = p.rip FROM process p "
      "    WHERE p.pid = (SELECT pid FROM current);"
      "  SELECT rip FROM cpu; END;",
      "context_switch", "32,32,32", "77\n1000\n2000\nARENA 0");
}

TEST(run_trigger_arena) {
  // Text a trigger only looks at is given back, text it stores is kept.
  CHECK_INTERRUPTS(
      "CREATE TABLE t (s TEXT);"
      "CREATE TRIGGER a AFTER INSERT ON interrupt BEGIN "
      "  SELECT 'ab' || 'cd'; END;"
      "CREATE TRIGGER b AFTER INSERT ON interrupt WHEN NEW.vector = 1 BEGIN "
      "  INSERT INTO t VALUES ('x' || 'y'); SELECT s FROM t; END;",
      "trigger_arena", "2,1,2", "abcd\nabcd\nxy\nabcd\nARENA 6");
  // What is overwritten is given back in the end: this stores 200 KB in an
  // arena of 64, and the last of it is intact.
  std::string many = "1";
  for (int k = 0; k < 1999; ++k) many += ",1";
  ::setenv("SQLOS_INTERRUPTS", many.c_str(), 1);
  CHECK_RUNS(
      "CREATE TABLE t (n INT, s TEXT, fixed TEXT);"
      "INSERT INTO t VALUES (0, '', 'a' || 'b');"
      "CREATE TRIGGER a AFTER INSERT ON interrupt BEGIN "
      "  UPDATE t SET n = n + 1, s = '" + std::string(95, '.') +
          "' || CAST(n AS TEXT);"
      "  SELECT length(s), substr(s, 96), fixed FROM t WHERE n = 2000; END;",
      "trigger_gc", "99|1999|ab", "");
  ::unsetenv("SQLOS_INTERRUPTS");
  // A CTE in a trigger starts over every time.
  CHECK_INTERRUPTS(
      "CREATE TRIGGER a AFTER INSERT ON interrupt BEGIN "
      "  WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c "
      "    WHERE n < 3) SELECT sum(n) FROM c; END;",
      "trigger_cte", "2,2", "6\n6\nARENA 0");
}

// The kernels themselves: nothing of them may be refused or warned about.
std::string kernel_sql(const std::vector<std::string>& files) {
  std::string sql;
  for (const std::string& file : files) {
    const std::string text = read_file(std::string(SQLOS_TEST_ROOT) +
                                       "/../limine-e9/kernel/src/sql/" + file);
    CHECK(!text.empty());
    sql += text;
  }
  return sql;
}
TEST(compile_processes) {
  CHECK_COMPILES(
      kernel_sql({"kernel.sql", "font.sql", "list.sql", "switch.sql"}),
      "processes");
}
TEST(compile_shell) {
  CHECK_COMPILES(
      kernel_sql({"kernel.sql", "font.sql", "shell.sql", "disk.sql", "switch.sql"}),
      "shell");
}

// The shell itself, on a pretended machine (see shell_driver.cpp).
TEST(run_wait_for_value) {
  // A condition on the value read keeps the read waiting, like any other.
  CHECK_RUNS("SELECT value FROM io_8_read WHERE port = 503 AND wait = 7 "
             "AND value & 128 = 0;",
             "wait_value", "SLEEP 7 (x7)", "208");
  CHECK_RUNS("SELECT value FROM io_8_read WHERE port = 503 AND wait = 7 "
             "AND value & 128 = 0;",
             "wait_value_met", "80", "80");
  // Without a budget it is a filter on the one attempt there is.
  CHECK_RUNS("SELECT value FROM io_8_read WHERE port = 503 AND value = 1;",
             "wait_value_once", "", "208");
}

TEST(run_shell) {
  ++::testing::check_count();
  const EmitOutcome o = emit_program(
      kernel_sql({"kernel.sql", "font.sql", "shell.sql", "disk.sql", "switch.sql"}));
  CHECK(o.generated);
  const std::string base = temp_dir() + "/run_shell";
  CHECK(write_file(base + ".gen.cpp", o.code));
  const std::string log = compile_log(
      "run_shell", "g++ -std=c++17 -O1 -DSQLOS_HOSTED "
                   "-DSQLOS_PHYS_BYTES=0x1000000 -DSQLOS_TABLE_CAP=4096 "
                   "-DSQLOS_ARENA_BYTES=0x200000 "
                   "-Wall -Wextra -Werror -I " + shell_quote(include_dir()) +
                   " " + shell_quote(base + ".gen.cpp") + " " +
                   shell_quote(std::string(SQLOS_TEST_ROOT) +
                               "/tests/shell_driver.cpp") +
                   " -o " + shell_quote(base + ".prog"));
  CHECK_EQ(log, std::string());
  CHECK(write_file(base + ".in",
      "select 1 + 2 * 3, 2 ^ 3, 'it''s' as text, 7 % 0;\n"
      "create table cat (name text, age int)\n"
      "insert into cat values ('Miso', 3), ('Tofu', 11), ('Nori', null)\n"
      "select * from cat where age is null or name like 'T%' order by age, name\n"
      "select count(*), sum(age), max(name) from cat\n"
      "update cat set age = age * 2 where name = 'Miso'\n"
      "delete from cat where age > 6\n"
      "select name, age from cat order by name desc limit 1\n"
      "select nope from cat\n"
      "selec 1\n"
      "insert into process (name) values ('hare')\n"
      "delete from process\n"
      "select name from process\n"));
  (void)run_cmd(shell_quote(base + ".prog") + " < " +
                    shell_quote(base + ".in") + " > " +
                    shell_quote(base + ".out"), base + ".run.log");
  CHECK_EQ(read_file(base + ".out"), std::string(
      "SQL-OS the shell is SQL, and so is the kernel.\n"
      "help says what there is.\n"
      "\n"
      "sql> select 1 + 2 * 3, 2 ^ 3, 'it''s' as text, 7 % 0;\n"
      "1 + 2 * 3  2 ^ 3  text  7 % 0\n"
      "---------  -----  ----  -----\n"
      "        7      8  it's  null\n"
      "1 row\n"
      "sql> create table cat (name text, age int)\n"
      "cat is a table\n"
      "sql> insert into cat values ('Miso', 3), ('Tofu', 11), ('Nori', null)\n"
      "3 rows in\n"
      "sql> select * from cat where age is null or name like 'T%' "
      "order by age, name\n"
      "name  age\n"
      "----  ----\n"
      "Tofu    11\n"
      "Nori  null\n"
      "2 rows\n"
      "sql> select count(*), sum(age), max(name) from cat\n"
      "count(*)  sum(age)  max(name)\n"
      "--------  --------  ---------\n"
      "       3        14  Tofu\n"
      "1 row\n"
      "sql> update cat set age = age * 2 where name = 'Miso'\n"
      "1 row changed\n"
      "sql> delete from cat where age > 6\n"
      "1 row gone\n"
      "sql> select name, age from cat order by name desc limit 1\n"
      "name  age\n"
      "----  ----\n"
      "Nori  null\n"
      "1 row\n"
      "sql> select nope from cat\n"
      "no column called nope\n"
      "sql> selec 1\n"
      "I don't understand \"selec\" there\n"
      "sql> insert into process (name) values ('hare')\n"
      "1 to be started\n"
      "sql> delete from process\n"
      "2 rows gone\n"
      "You have deleted the shell. Here is another one.\n"
      "sql> select name from process\n"
      "name\n"
      "-----\n"
      "IDLE\n"
      "SHELL\n"
      "2 rows\n"));

  // Joins, groups, IN, and programs, which take turns with what is typed. The
  // echo of what was typed is left out here.
  const auto says = [&](const std::string& input) {
    CHECK(write_file(base + ".in", input));
    (void)run_cmd(shell_quote(base + ".prog") + " < " +
                      shell_quote(base + ".in") + " > " +
                      shell_quote(base + ".out"), base + ".run.log");
    std::string out;
    bool echo = false;
    std::istringstream lines(read_file(base + ".out"));
    for (std::string line; std::getline(lines, line);) {
      if (line.rfind("sql> ", 0) == 0) {
        echo = true;
      } else if (echo) {
        out += line + "\n";
      }
    }
    return out;
  };
  const std::string pets =
      "create table cat (id, name, owner)\n"
      "create table person (id, name, town)\n"
      "insert into person values (1, 'Ada', 'Bonn'), (2, 'Bo', 'Oslo'), (3, 'Cy', 'Bonn')\n"
      "insert into cat values (1, 'Miso', 1), (2, 'Tofu', 1), (3, 'Nori', 2), (4, 'Stray', null)\n";
  const std::string made =
      "cat is a table\nperson is a table\n3 rows in\n4 rows in\n";
  CHECK_EQ(says(pets +
      "select c.name, p.name as who from cat c join person p on c.owner = p.id order by who, 1\n"
      "select p.name, count(c.id) from person p left join cat c on owner = p.id group by 1 order by 2 desc\n"
      "select town, count(*) from person group by town having count(*) > 1\n"
      "select 1 in (2, null), 1 in (1, null), 1 not in (2, 3)\n"
      "select name from cat where id not in (1, 3) and name not like 'S%'\n"
      "select name from cat, person\n"
      "select name, town from person group by town\n"), made +
      "c.name  who\n------  ---\nMiso    Ada\nTofu    Ada\nNori    Bo\n3 rows\n"
      "p.name  count(c.id)\n------  -----------\nAda               2\n"
      "Bo                1\nCy                0\n3 rows\n"
      "town  count(*)\n----  --------\nBonn         2\n1 row\n"
      "1 in (2, null)  1 in (1, null)  1 not in (2, 3)\n"
      "--------------  --------------  ---------------\n"
      "null                         1                1\n1 row\n"
      "name\n----\nTofu\n1 row\n"
      "name is in more than one table: say whose\n"
      "name has to be in GROUP BY, or in a count, sum, min or max\n");
  CHECK_EQ(says("create table t (n)\ninsert into t values (1)\n"
      "create program five as update t set n = n + 1; update t set n = n * 2; repeat 5\n"
      "insert into process (name) values ('five')\n"
      "select n from t\n"
      "create program oops as select n % 7 as day from t; drop table nope; drop table t\n"
      "insert into process (name) values ('oops')\n"
      "create program beat as update t set n = 0; sleep 50; repeat\n"
      "insert into process (name) values ('beat')\n"
      "select n, p.name from t, process p where p.name = 'BEAT'\n"
      "drop program beat\n"
      "select count(*) from process where name = 'BEAT'\n"
      "drop program hare\n"
      "repeat\n"),
      "t is a table\n1 row in\n"
      "five is a program: INSERT INTO process (name) VALUES ('five') runs it\n"
      "1 to be started\n"
      "n\n--\n94\n1 row\n"
      "oops is a program: INSERT INTO process (name) VALUES ('oops') runs it\n"
      "1 to be started\n"
      "oops (3) says\nday\n---\n  3\n1 row\n"
      "oops (3) failed: no table called nope\n"
      "beat is a program: INSERT INTO process (name) VALUES ('beat') runs it\n"
      "1 to be started\n"
      "n  p.name\n-  ------\n0  BEAT\n1 row\n"
      "beat is no more\n"
      "count(*)\n--------\n       0\n1 row\n"
      "hare is the kernel's, and doesn't let you do that\n"
      "only a program can repeat\n");

  // With a disk: what is on it after CREATE DATABASE is there at the next
  // start, and one that has something on it is left as it is.
  const auto boot = [&](const std::string& disk, const std::string& input) {
    CHECK(write_file(base + ".in", input));
    (void)run_cmd("SQLOS_DISK=" + shell_quote(disk) + " " +
                      shell_quote(base + ".prog") + " < " +
                      shell_quote(base + ".in") + " > " +
                      shell_quote(base + ".out"), base + ".run.log");
    return read_file(base + ".out");
  };
  const std::string disk = base + ".disk";
  CHECK(write_file(disk, std::string(512 * 512, '\0')));
  (void)boot(disk, "create table cat (name, age)\ncreate database\n"
                   "insert into cat values ('it''s Miso', 3), ('Tofu', null)\n"
                   "update cat set age = age + 1\n");
  const std::string again = boot(disk, "select * from cat\n");
  CHECK(again.find("3 statements said again\n") != std::string::npos);
  CHECK(again.find("it's Miso     4\nTofu       null\n2 rows\n") !=
        std::string::npos);
  std::string foreign(512 * 512, '\0');
  foreign[1080] = 'S';  // where ext2 has its magic number
  CHECK(write_file(disk, foreign));
  CHECK(boot(disk, "create database\ncreate table t (a)\n")
            .find("it has to be blank") != std::string::npos);
  CHECK(read_file(disk) == foreign);
}

TEST(refusals_wait) {
  // `wait` is a scan parameter, not a column to filter on.
  CHECK_REFUSED("SELECT value FROM io_8_read WHERE port = 96 AND wait > 5;",
                "not yet compiled: io read tables support only WHERE wait");
  CHECK_REFUSED("SELECT value FROM io_8_read WHERE port = 96 AND wait = port;",
                "not yet compiled: io read tables support only WHERE wait");
  CHECK_REFUSED("SELECT value FROM io_8_read WHERE port = 96 AND wait + 1 = 5;",
                "not yet compiled: io read tables support only WHERE wait");
}

// Every other conjunct still filters: `wait` is optional, and an absent
// contract must not turn the rest of the WHERE into nothing.
TEST(run_read_filter_still_applies) {
  ++::testing::check_count();
  check_runs(__FILE__, __LINE__,
             "SELECT port FROM io_8_read WHERE port = 96 AND value = 1;"
             "SELECT port FROM io_8_read WHERE port = 96 AND value = 170;",
             "read_filters", "96", "0xAA", false, "");
}

TEST(run_expr_arith) {
  CHECK_RUNS(
      "CREATE TABLE t (a INT, r REAL);"
      "INSERT INTO t VALUES (10, 2.5);"
      "INSERT INTO t VALUES (-3, -1.5);"
      "SELECT a + 1, a * 2, abs(a), -a FROM t WHERE a = 10;"
      "SELECT a / 3, a % 7, r * 4 FROM t WHERE a = 10;"
      "SELECT a & 3, a | 4, a << 1 FROM t WHERE a = 10;",
      "arith", "11|20|10|-10\n3|3|10\n2|14|20", "");
}

TEST(run_expr_text) {
  CHECK_RUNS(
      "CREATE TABLE t (b TEXT);"
      "INSERT INTO t VALUES ('Hello');"
      "SELECT length(b), lower(b), upper(b), substr(b, 1, 3) FROM t;"
      "SELECT b || '!', replace(b, 'l', 'L'), trim('  pad  ') FROM t;"
      "SELECT hex(255), coalesce(NULL, 'x'), nullif('same', 'same') FROM t;",
      "text",
      "5|hello|HELLO|Hel\n"
      "Hello!|HeLLo|pad\n"
      "FF|x|NULL",
      "");
}

TEST(run_expr_case_cast) {
  CHECK_RUNS(
      "CREATE TABLE t (a INT);"
      "INSERT INTO t VALUES (10);"
      "INSERT INTO t VALUES (-3);"
      "SELECT CASE WHEN a > 0 THEN 'pos' ELSE 'neg' END FROM t;"
      "SELECT CASE a WHEN 10 THEN 'ten' ELSE 'other' END FROM t WHERE a = 10;"
      "SELECT CAST('42' AS INT), CAST(3.9 AS INT), CAST(7 AS TEXT), "
      "CAST(1 AS BOOL) FROM t WHERE a = 10;",
      "case_cast",
      "pos\n"
      "neg\n"
      "ten\n"
      "42|3|7|true",
      "");
}

TEST(run_expr_logic) {
  CHECK_RUNS(
      "CREATE TABLE t (a INT, b TEXT);"
      "INSERT INTO t VALUES (10, 'Hello');"
      "SELECT 'Hello' LIKE 'H%', 'x' NOT LIKE 'y', 'A' ILIKE 'a' FROM t;"
      "SELECT a IS NULL, b IS NOT NULL FROM t;"
      "SELECT a BETWEEN 8 AND 12, a NOT BETWEEN 1 AND 5 FROM t;"
      "SELECT a IN (10, 20), a NOT IN (1, 2), NOT (a > 0) FROM t;",
      "logic",
      "true|true|true\n"
      "false|true\n"
      "true|true\n"
      "true|true|false",
      "");
}

TEST(run_swap_update) {
  CHECK_RUNS(
      "CREATE TABLE t (a INT, b INT);"
      "INSERT INTO t VALUES (1, 2);"
      "UPDATE t SET a = b, b = a;"
      "SELECT a, b FROM t;",
      "swap", "2|1", "");
}

TEST(run_alter_chain) {
  CHECK_RUNS(
      "CREATE TABLE t (a INT, b TEXT);"
      "INSERT INTO t VALUES (1, 'x');"
      "ALTER TABLE t RENAME COLUMN a TO z;"
      "ALTER TABLE t ADD COLUMN c REAL;"
      "ALTER TABLE t DROP COLUMN b;"
      "UPDATE t SET c = 2.5;"
      "ALTER TABLE t RENAME TO t2;"
      "SELECT z, c FROM t2;",
      "alter", "1|2.5", "");
}

TEST(run_delete_variants) {
  CHECK_RUNS(
      "CREATE TABLE t (a INT);"
      "INSERT INTO t VALUES (1), (2), (3), (4);"
      "DELETE FROM t WHERE a % 2 = 0;"
      "SELECT a FROM t;"
      "DELETE FROM t;"
      "SELECT a FROM t;",
      "deletes", "1\n3", "");
}

TEST(run_ctas_and_insert_select) {
  CHECK_RUNS(
      "CREATE TABLE t (a INT, b TEXT);"
      "INSERT INTO t VALUES (7, 'q'), (8, 'r');"
      "CREATE TABLE s AS SELECT * FROM t;"
      "CREATE TABLE u (a INT);"
      "INSERT INTO u SELECT a * 10 FROM t;"
      "SELECT * FROM s;"
      "SELECT a FROM u;",
      "ctas", "7|q\n8|r\n70\n80", "");
}

TEST(run_insert_subset_columns) {
  CHECK_RUNS(
      "CREATE TABLE t (a INT, b TEXT, c INT);"
      "INSERT INTO t (b) VALUES ('only');"
      "SELECT a, b, c FROM t;",
      "subset", "NULL|only|NULL", "");
}

TEST(run_star_forms) {
  CHECK_RUNS(
      std::string(kSchema) +
          "INSERT INTO users VALUES (1, 'ada', 36, TRUE);"
          "INSERT INTO users VALUES (2, 'bob', 25, FALSE);"
          "SELECT id, u.* FROM users u WHERE id = 1;"
          "SELECT * FROM users WHERE id = 2;",
      "stars", "1|1|ada|36|true\n2|bob|25|false", "");
}

TEST(run_cte_alias_and_shadow) {
  CHECK_RUNS(
      std::string(kSchema) +
          "INSERT INTO nodes VALUES (1, NULL, 0);"
          "WITH RECURSIVE walk(d) AS ("
          "  SELECT depth FROM nodes"
          "  UNION ALL"
          "  SELECT d + 1 FROM walk WHERE d < 3"
          ") SELECT d, walk.* FROM walk WHERE d >= 2;",
      "cte_alias", "2|2\n3|3", "");
}

TEST(run_values_statement) {
  CHECK_RUNS("VALUES (1, 'a'), (2, 'bb');", "values", "1|a\n2|bb", "");
}

TEST(run_scalar_subquery) {
  // One row: the value itself, in a select list with an outer FROM.
  CHECK_RUNS(std::string(kSchema) +
                 "INSERT INTO users (id, name) VALUES (1, 'ada'), (2, 'bob');"
                 "SELECT (SELECT name FROM users WHERE id = 1) FROM users;",
             "sq_select_list", "ada\nada", "");
  // No rows: NULL (standard scalar-subquery semantics).
  CHECK_RUNS(std::string(kSchema) +
                 "SELECT (SELECT name FROM users WHERE id = 99);",
             "sq_empty", "NULL", "");
  // No FROM at all: a bare scalar.
  CHECK_RUNS(std::string(kSchema) + "SELECT (SELECT 42);", "sq_bare", "42", "");
  // Driving a WHERE predicate.
  CHECK_RUNS(std::string(kSchema) +
                 "INSERT INTO users (id, name) VALUES (1, 'ada'), (2, 'bob');"
                 "SELECT name FROM users WHERE id = "
                 "(SELECT id FROM users WHERE name = 'bob');",
             "sq_where", "bob", "");
  // Feeding an UPDATE.
  CHECK_RUNS(std::string(kSchema) +
                 "INSERT INTO users (id, name) VALUES (1, 'ada');"
                 "UPDATE users SET age = (SELECT id FROM users) "
                 "WHERE name = 'ada';"
                 "SELECT age FROM users;",
             "sq_update", "1", "");
  // Statement CTEs are visible inside the subquery: the validator's
  // subquery scope keeps CTEs and hides FROM relations; codegen matches.
  CHECK_RUNS(std::string(kSchema) +
                 "WITH RECURSIVE fib(n, a, b) AS (SELECT 0, 0, 1 "
                 "UNION ALL SELECT n + 1, b, a + b FROM fib WHERE n < 5) "
                 "SELECT (SELECT a FROM fib WHERE n = 5);",
             "sq_cte", "5", "");
  // Two rows: standard SQL says error -> trap (SIGILL), never a wrong row.
  CHECK_DIES(std::string(kSchema) +
                 "INSERT INTO users (id, name) VALUES (1, 'ada'), (2, 'bob');"
                 "SELECT (SELECT id FROM users);",
             "sq_multi_row");
}

// --- the v1 page allocator, written entirely as SQL --------------------------
// State: a bitmap in volatile_memory (bit set = claimed; the image starts
// zeroed, so pool bytes [32..8191] = frames [256..65535] begin fully free),
// a one-row `meta` cursor (the next byte that may hold a clear bit), and a
// `pages` registry of (frame, owner). Claim: insert the registry row from
// the hinted byte's lowest clear bit, set that bit, advance the cursor when
// the byte fills. Free: clear the bit and rewind the cursor to the freed
// byte, so reclaimed frames are handed out again. The bitmap holds the bit
// MASK (1,2,4..128) while a frame holds the bit INDEX (0..7), so the claim
// converts mask -> index with a CASE, and free converts back with
// 1 << (frame % 8). No allocator C++ exists anywhere: every statement is
// ordinary standard SQL over tables that were already there.
static std::string alloc_page(const char* owner) {
  return std::string(
             "INSERT INTO pages (frame, owner) "
             "SELECT address * 8 + CASE ((~value) & (value + 1)) "
             "WHEN 1 THEN 0 WHEN 2 THEN 1 WHEN 4 THEN 2 WHEN 8 THEN 3 "
             "WHEN 16 THEN 4 WHEN 32 THEN 5 WHEN 64 THEN 6 ELSE 7 END, '") +
         owner +
         "' FROM volatile_memory "
         "WHERE address = (SELECT cursor FROM meta WHERE id = 0) "
         "AND value < 255 AND address <= 8191;"
         "UPDATE volatile_memory SET value = value | ((~value) & (value + 1)) "
         "WHERE address = (SELECT cursor FROM meta WHERE id = 0) "
         "AND value < 255 AND address <= 8191;"
         "UPDATE meta SET cursor = cursor + 1 WHERE id = 0 AND "
         "(SELECT value FROM volatile_memory "
         " WHERE address = (SELECT cursor FROM meta WHERE id = 0)) = 255;";
}

static std::string free_page(const char* owner) {
  const std::string own = std::string("'") + owner + "'";
  return std::string(
             "UPDATE volatile_memory SET value = value & (255 - (1 << "
             "((SELECT frame FROM pages WHERE owner = ") +
         own + ") % 8))) WHERE address = (SELECT frame FROM pages WHERE owner = " +
         own + ") / 8;"
              "UPDATE meta SET cursor = CASE WHEN (SELECT frame FROM pages WHERE owner = " +
         own + ") / 8 < cursor THEN (SELECT frame FROM pages WHERE owner = " +
         own + ") / 8 ELSE cursor END WHERE id = 0;"
              "DELETE FROM pages WHERE owner = " +
         own + ";";
}

// Claim, free, reuse, and exhaustion — the whole allocator contract in one
// program. Frames come back in bit order within a byte (256, then 257);
// after a forced cursor advance a free rewinds the cursor, so the next
// claim hands the same frame back; with the cursor past the pool the claim
// matches no rows and the registry stays put.
TEST(run_page_allocator) {
  CHECK_RUNS(
      "CREATE TABLE meta (id INT, cursor INT);"
      "CREATE TABLE pages (frame INT, owner TEXT);"
      "INSERT INTO meta (id, cursor) VALUES (0, 32);" +
          alloc_page("A") + alloc_page("B") +
          "SELECT frame, owner FROM pages;"
          "SELECT value FROM volatile_memory WHERE address = 32;"
          "UPDATE meta SET cursor = 40 WHERE id = 0;" +
          free_page("A") +
          "SELECT frame, owner FROM pages;" +
          alloc_page("C") +
          "SELECT frame, owner FROM pages;"
          "SELECT value FROM volatile_memory WHERE address = 32;"
          "UPDATE meta SET cursor = 8192 WHERE id = 0;" +
          alloc_page("D") + "SELECT frame, owner FROM pages;",
      "page_allocator",
      "256|A\n257|B\n"
      "3\n"
      "257|B\n"
      "257|B\n256|C\n"
      "3\n"
      "257|B\n256|C",
      "");
}

TEST(run_empty_program) { CHECK_RUNS("", "empty", "", ""); }

// --- virtual memory, written entirely as SQL ---------------------------------
// phys is a qword window onto RAM: SQL stores page-table entries the way it
// stores any other word, and nothing in C++ knows what an entry means.
// Words, not bytes: 1048579 carries flag bits above a frame number.
TEST(run_phys_qword) {
  CHECK_RUNS(
      "INSERT INTO phys (address, value) VALUES (1048576, 1048579);"
      "SELECT value FROM phys WHERE address = 1048576;"
      "UPDATE phys SET value = 70001 WHERE address = 1048576;"
      "SELECT value FROM phys WHERE address = 1048576;",
      "phys_qword",
      "1048579\n70001",
      "");
}

// cr3_write activates a root. Hosted there is no MMU, so the driver reports
// the load the way it reports a port write. Both INSERT forms (named column,
// whole-row) reach the same runtime call.
TEST(run_cr3_write) {
  CHECK_RUNS("INSERT INTO cr3_write (value) VALUES (4096);"
             "INSERT INTO cr3_write VALUES (8192);",
             "cr3_write",
             "CR3 8192 (x2)",
             "");
}

// Five phys words build one 4 KiB mapping — PML4 -> PDPT -> PD -> PT ->
// data frame — for virtual address 4097 (page index 1, offset 1), then
// cr3_write points the walker at that root. The byte written through
// virt_memory lands in byte 1 of the data frame's little-endian word, so
// the last SELECT shows it from the physical side.
TEST(run_virt_mapping) {
  CHECK_RUNS(
      "INSERT INTO phys (address, value) VALUES (1048576, 1052675);"
      "INSERT INTO phys (address, value) VALUES (1052672, 1056771);"
      "INSERT INTO phys (address, value) VALUES (1056768, 1060867);"
      "INSERT INTO phys (address, value) VALUES (1060872, 1064963);"
      "INSERT INTO cr3_write (value) VALUES (1048576);"
      "INSERT INTO virt_memory (address, value) VALUES (4097, 65);"
      "SELECT value FROM virt_memory WHERE address = 4097;"
      "UPDATE virt_memory SET value = 66 WHERE address = 4097;"
      "SELECT value FROM virt_memory WHERE address = 4097;"
      "SELECT value FROM phys WHERE address = 1064960;",
      "virt_mapping",
      "65\n66\n16896\nCR3 1048576 (x1)",
      "");
}

// The whole protocol as one program: read the live root from
// boot_info.cr3, claim frames from the SQL allocator, write a subtree slot
// in the live PML4 *guarded* by the slot being zero, link pdpt -> pd -> pt
// -> data (indices 1, 2, 3, 4 of virtual address 1*2^39 + 2*2^30 +
// 3*2^21 + 4*2^12 + 5), activate through cr3_write, then read and write
// through virt_memory and finally re-point the PTE at a sixth frame —
// after the flush the same virtual address translates to the new frame
// and the old frame keeps its byte. Every address is computed from the
// allocator registry; nothing but access code lives in C++.
TEST(run_virt_protocol) {
  const std::string va = "551909605381";  // indices (1, 2, 3, 4), offset 5
  CHECK_RUNS(
      "CREATE TABLE meta (id INT, cursor INT);"
      "CREATE TABLE pages (frame INT, owner TEXT);"
      "INSERT INTO meta (id, cursor) VALUES (0, 32);" +
          alloc_page("pdpt") + alloc_page("pd") + alloc_page("pt") +
          alloc_page("data") +
          // guarded slot: only link when live PML4 slot 1 is zero
          "INSERT INTO phys (address, value) "
          "SELECT (SELECT cr3 FROM boot_info) + 8, frame * 4096 + 3 "
          "FROM pages WHERE owner = 'pdpt' AND (SELECT value FROM phys "
          "WHERE address = (SELECT cr3 FROM boot_info) + 8) = 0;"
          "INSERT INTO phys (address, value) "
          "SELECT (SELECT frame FROM pages WHERE owner = 'pdpt') * 4096 + 16,"
          " frame * 4096 + 3 FROM pages WHERE owner = 'pd';"
          "INSERT INTO phys (address, value) "
          "SELECT (SELECT frame FROM pages WHERE owner = 'pd') * 4096 + 24,"
          " frame * 4096 + 3 FROM pages WHERE owner = 'pt';"
          "INSERT INTO phys (address, value) "
          "SELECT (SELECT frame FROM pages WHERE owner = 'pt') * 4096 + 32,"
          " frame * 4096 + 3 FROM pages WHERE owner = 'data';"
          "INSERT INTO cr3_write (value) SELECT cr3 FROM boot_info;"
          "INSERT INTO virt_memory (address, value) VALUES (" +
          va + ", 77);"
               "SELECT value FROM virt_memory WHERE address = " + va + ";"
               "SELECT value FROM phys WHERE address = "
               "(SELECT frame FROM pages WHERE owner = 'data') * 4096;" +
          alloc_page("data2") +
          "UPDATE phys SET value = (SELECT frame FROM pages "
          "WHERE owner = 'data2') * 4096 + 3 "
          "WHERE address = (SELECT frame FROM pages WHERE owner = 'pt') "
          "* 4096 + 32;"
          "INSERT INTO cr3_write (value) SELECT cr3 FROM boot_info;"
          "SELECT value FROM virt_memory WHERE address = " +
          va + ";"
               "INSERT INTO virt_memory (address, value) VALUES (" +
          va + ", 88);"
               "SELECT value FROM virt_memory WHERE address = " + va + ";"
               "SELECT value FROM phys WHERE address = "
               "(SELECT frame FROM pages WHERE owner = 'data2') * 4096;"
               "SELECT value FROM phys WHERE address = "
               "(SELECT frame FROM pages WHERE owner = 'data') * 4096;"
               "SELECT frame, owner FROM pages;"
               "SELECT value FROM volatile_memory WHERE address = 32;",
      "virt_protocol",
      "77\n"
      "84662395338752\n"
      "0\n"
      "88\n"
      "96757023244288\n"
      "84662395338752\n"
      "256|pdpt\n"
      "257|pd\n"
      "258|pt\n"
      "259|data\n"
      "260|data2\n"
      "31\n"
      "CR3 4096 (x2)",
      "");
}

// Contract violations that validation cannot see trap at run time: a phys
// address past the hosted window, and virtual addresses whose tables were
// never built (the seeded PML4 is zeroed, so nothing is present).
TEST(run_vm_traps) {
  CHECK_DIES(std::string("SELECT value FROM phys WHERE address = 3145728;"),
             "phys_range");
  CHECK_DIES(std::string("SELECT value FROM virt_memory WHERE address = 4097;"),
             "virt_unmapped");
  CHECK_DIES(std::string(
                 "INSERT INTO virt_memory (address, value) VALUES (4097, 65);"),
             "virt_store_unmapped");
}

// Column names reach the host: each result set announces itself with an
// "H col|col" line before its rows when the header callback is installed
// (SQLOS_SHOW_HEADERS). Every run_* test above passes a null callback,
// covering the other branch of the generated `if (sink.hdr != nullptr)`.
TEST(run_column_headers) {
  ++::testing::check_count();
  check_runs(__FILE__, __LINE__,
             std::string(kSchema) +
                 "INSERT INTO users VALUES (1, 'ada', 36, TRUE);"
                 "INSERT INTO users VALUES (2, 'bob', 25, FALSE);"
                 "SELECT * FROM users;"
                 "SELECT id AS user_id, name FROM users WHERE id = 2;"
                 "SELECT 7 AS seven;",
             "headers",
             "H id|name|age|active\n"
             "1|ada|36|true\n"
             "2|bob|25|false\n"
             "H user_id|name\n"
             "2|bob\n"
             "H seven\n"
             "7",
             "", true);
}

// The boot tables scan host-filled runtime storage like any other table:
// the driver installs a fake boot environment, and both star expansion
// and a typed WHERE over the memory map come back as regular result sets
// (headers on, so the announced names are covered too).
TEST(run_boot_tables) {
  CHECK_COMPILES("SELECT * FROM boot_info; SELECT * FROM memory_map;",
                 "boot");
  ++::testing::check_count();
  check_runs(__FILE__, __LINE__,
             "SELECT * FROM boot_info;"
             "SELECT base, length, type FROM memory_map WHERE type = 'usable';"
             "SELECT base, length FROM memory_map;",
             "boot_tables",
             "H hhdm_offset|kernel_phys_base|kernel_virt_base|bootloader|"
             "bootloader_version|cmdline|firmware|framebuffer_addr|"
             "framebuffer_width|framebuffer_height|framebuffer_bpp|"
             "module_count|boot_time|cr3\n"
             "0xffff800000000000|0x100000|0xffffffff81000000|Limine|test|"
             "/vmlinuz root=/dev/sda1|x86bios|0xfd000000|1024|768|32|1|"
             "1767225600|4096\n"
             "H base|length|type\n"
             "1048576|2146435072|usable\n"
             "H base|length\n"
             "0|1048576\n"
             "1048576|2146435072\n"
             "4244434944|16777216",
             "", true);
}
