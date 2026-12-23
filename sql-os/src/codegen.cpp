// Ahead-of-time compiler: validated SQL statements -> one C++ translation
// unit. Nothing is ever interpreted: the generated file includes
// sqlos/runtime/sqlos_runtime.hpp and is compiled with g++ -ffreestanding
// into the running program. Constructs outside the compiler's current
// surface (outer joins, GROUP BY, windows, set operations, ...) are refused
// explicitly with "not yet compiled: ..." — semantics are never dropped
// silently.

#include "sqlos/codegen.hpp"

#include <algorithm>
#include <cstddef>
#include <functional>
#include <iomanip>
#include <map>
#include <memory>
#include <set>
#include <sstream>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "sqlos/catalog.hpp"

namespace sqlos {
namespace {

using K = sql::Expr::Kind;

// ---------------------------------------------------------------- helpers ---

std::string lower(std::string_view s) {
  std::string out(s);
  for (char& c : out) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  return out;
}

std::string upper(std::string_view s) {
  std::string out(s);
  for (char& c : out) {
    if (c >= 'a' && c <= 'z') c = static_cast<char>(c - 'a' + 'A');
  }
  return out;
}

std::string q(const std::string& s) { return "'" + s + "'"; }

std::string bool_lit(bool b) { return b ? "true" : "false"; }

std::string join_dot(const std::vector<std::string>& parts) {
  std::string out;
  for (const std::string& p : parts) {
    if (!out.empty()) out += '.';
    out += p;
  }
  return out;
}

// Mirror of the validator's naming for unnamed select items.
std::string derive_name(const sql::Expr& e) {
  if (e.kind == K::ColumnRef && !e.parts.empty()) return e.parts.back();
  if (e.kind == K::FunctionCall && !e.parts.empty()) return e.parts.back();
  return "?column?";
}

// Round-trip-safe spelling of a double literal.
std::string fmt_double(double v) {
  std::ostringstream ss;
  ss << std::setprecision(17) << v;
  std::string out = ss.str();
  if (out.find('.') == std::string::npos && out.find('e') == std::string::npos &&
      out.find('E') == std::string::npos) {
    out += ".0";
  }
  return out;
}

// Escapes into a C string literal. Octal escapes are exactly three digits,
// so the literal's byte count equals the original byte count.
std::string c_string(const std::string& raw) {
  std::string out = "\"";
  for (unsigned char ch : raw) {
    switch (ch) {
      case '\\':
        out += "\\\\";
        break;
      case '"':
        out += "\\\"";
        break;
      case '\n':
        out += "\\n";
        break;
      case '\r':
        out += "\\r";
        break;
      case '\t':
        out += "\\t";
        break;
      default:
        if (ch >= 32 && ch <= 126) {
          out += static_cast<char>(ch);
        } else {
          out += '\\';
          out += static_cast<char>('0' + ((ch >> 6) & 7));
          out += static_cast<char>('0' + ((ch >> 3) & 7));
          out += static_cast<char>('0' + (ch & 7));
        }
    }
  }
  out += '"';
  return out;
}

// Identifier-safe spelling of a lower-case key.
std::string sanitize(const std::string& s) {
  std::string out;
  for (char c : s) {
    const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                    (c >= '0' && c <= '9') || c == '_';
    if (ok) {
      out += (c >= 'A' && c <= 'Z') ? static_cast<char>(c - 'A' + 'a') : c;
    } else {
      out += '_';
    }
  }
  return out;
}

// NOT NULL / PRIMARY KEY make a column reject NULL at runtime.
bool col_def_not_null(const sql::ColumnDef& def) {
  for (const sql::ColumnConstraint& c : def.constraints) {
    if (c.kind == sql::ColumnConstraint::Kind::NotNull ||
        c.kind == sql::ColumnConstraint::Kind::PrimaryKey) {
      return true;
    }
  }
  return false;
}

// Indents every line of generated code (purely cosmetic).
std::string indent(const std::string& code, const std::string& pad) {
  if (code.empty()) return code;
  std::string out;
  std::size_t start = 0;
  while (start < code.size()) {
    const std::size_t nl = code.find('\n', start);
    if (nl == std::string::npos) {
      out += pad + code.substr(start);
      break;
    }
    out += pad + code.substr(start, nl - start + 1);
    start = nl + 1;
  }
  return out;
}

// --- WHERE-contract scanning (hardware tables) ------------------------------

// Calls fn on every column reference of an expression that belongs to the
// statement itself: subqueries carry their own (uncorrelated) scope, so what
// they reference is not the statement's.
template <typename Fn>
void visit_columns(const sql::Expr& e, const Fn& fn) {
  if (e.kind == K::ColumnRef) {
    fn(e);
    return;
  }
  for (const sql::ExprPtr& a : e.args) {
    if (a) visit_columns(*a, fn);
  }
  if (e.operand) visit_columns(*e.operand, fn);
  if (e.else_result) visit_columns(*e.else_result, fn);
  for (const sql::ExprPtr& r : e.results) {
    if (r) visit_columns(*r, fn);
  }
}

// The one hardware relation of a statement: how it is called and what
// columns it has. With other relations around, a name is the hardware's when
// it is qualified with its key, or bare and one of its columns (the validator
// has already rejected a bare name two relations share).
struct HwRel {
  std::string key;
  std::vector<std::string> columns;

  bool owns(const sql::Expr& ref) const {
    if (ref.parts.size() >= 2) {
      return lower(ref.parts[ref.parts.size() - 2]) == key;
    }
    return !ref.parts.empty() &&
           std::find(columns.begin(), columns.end(), lower(ref.parts[0])) !=
               columns.end();
  }
  // `e` is exactly this relation's `column`.
  bool is(const sql::Expr* e, const std::string& column) const {
    return e != nullptr && e->kind == K::ColumnRef && !e->parts.empty() &&
           lower(e->parts.back()) == column && owns(*e);
  }
  // The expression reads this relation's `column` somewhere.
  bool reads(const sql::Expr& e, const std::string& column) const {
    bool found = false;
    visit_columns(e, [&](const sql::Expr& ref) {
      if (is(&ref, column)) found = true;
    });
    return found;
  }
  // The expression needs a row of this relation, so it cannot be what
  // selects that row.
  bool reads_any(const sql::Expr& e) const {
    bool found = false;
    visit_columns(e, [&](const sql::Expr& ref) {
      if (owns(ref)) found = true;
    });
    return found;
  }
};

void collect_conjuncts(const sql::Expr* e, std::vector<const sql::Expr*>* out) {
  if (e->kind == K::Binary && upper(e->name) == "AND" && e->args.size() == 2 &&
      e->args[0] && e->args[1]) {
    collect_conjuncts(e->args[0].get(), out);
    collect_conjuncts(e->args[1].get(), out);
    return;
  }
  out->push_back(e);
}

// A compilation refusal (always explicit — never a silent drop).
struct Refused {
  SourcePos pos;
  std::string message;
};

// ------------------------------------------------- compile-time schema ------

// One column of a user table: current lower-case name, stable storage field
// index (renames keep the index, drops leave the field allocated), NOT NULL.
struct ColInfo {
  std::string name;
  int idx = 0;
  bool not_null = false;
};

struct TableCG {
  std::string key;      // lower-case current name
  std::string storage;  // C++ variable (never empty)
  bool view = false;    // views have no storage of their own
  bool runtime = false;  // storage lives in the runtime header (host-filled)
  int field_count = 0;
  std::vector<ColInfo> columns;
};

// How a column reference resolves in generated code: a storage field read
// through a scan loop, or a named local Value (hardware rows).
struct ColSrc {
  bool is_field = true;
  std::string storage;  // field: struct variable
  int field = -1;       // field: cN index
  std::string local;    // local: Value variable name
  std::string loop;     // field: enclosing scan loop variable
};

std::string col_code(const ColSrc& src) {
  if (!src.is_field) return src.local;
  return src.storage + ".c" + std::to_string(src.field) + "[" + src.loop + "]";
}

struct Binding {
  std::string key;  // lower-case relation name (alias)
  std::vector<std::pair<std::string, ColSrc>> cols;
};

// A materialized CTE usable in FROM (no loop chosen yet).
struct CteInfo {
  std::string key;
  std::string storage;
  std::vector<ColInfo> cols;
};

struct Scope {
  std::vector<Binding> bindings;  // FROM relations visible to expressions
  std::vector<CteInfo> ctes;      // materialized CTEs usable in FROM
};

// One output column of an INSERT row: storage field (user table) or system
// column marker ("port" / "value" / "address").
struct EffCol {
  int field = -1;
  bool not_null = false;
  std::string sys_col;
};

// One FROM relation of a planned select that is scanned by a loop.
struct ScanLevel {
  std::string open;  // "for (...) {"
  std::string cond;  // what can be decided once this loop has its row
  std::string storage;  // the table it walks, and with which variable
  std::string loop;
};

// How one ORDER BY item sorts.
struct SortKey {
  bool descending = false;
  bool nulls_first = false;
};

// A planned select core: prologue and brackets around row emission.
// rows holds one entry per emitted row (VALUES emits several).
struct SelectParts {
  std::string pre;                 // evaluated once, before any row
  std::vector<ScanLevel> levels;   // scan loops, outermost first
  std::string head;                // the hardware access, inside the loops
  std::string cond_open;
  std::string tail;
  std::vector<std::string> names;
  std::vector<std::vector<std::string>> rows;

  bool aggregate = false;  // rows[0] is emitted once, after the loops
  std::string accumulate;  // ... and this runs for every input row
  std::string groups;      // GROUP BY: "for (...) {" over the groups instead
  std::string having;
  std::string number;      // row_number(): runs for every row there will be

  std::string buffer;          // ORDER BY: storage the rows are sorted in
  std::vector<SortKey> keys;   // its columns after the row's own
  std::vector<std::vector<std::string>> key_rows;  // aligned with `rows`

  std::string left;  // LIMIT / OFFSET counters ("" = none)
  std::string skip;
};

// What takes a query's rows: a sink, or code that uses the cells in place.
struct Consumer {
  std::string sink;
  std::function<std::string(const std::vector<std::string>&)> direct;
};

class Generator {
 public:
  explicit Generator(const std::vector<SourcePos>& positions)
      : positions_(positions) {
    register_boot_storage("boot_info", "sqlos::g_boot_info",
                          {"hhdm_offset", "kernel_phys_base",
                           "kernel_virt_base", "bootloader",
                           "bootloader_version", "cmdline", "firmware",
                           "framebuffer_addr", "framebuffer_width",
                           "framebuffer_height", "framebuffer_bpp",
                           "module_count", "boot_time", "cr3"});
    register_boot_storage("memory_map", "sqlos::g_memory_map",
                          {"base", "length", "type"});
    register_boot_storage("interrupt", "sqlos::g_interrupt",
                          {"vector", "error", "address"});
    std::vector<std::string> registers;
    for (const Column& c : catalog_.find("cpu")->columns) {
      registers.push_back(c.name);
    }
    register_boot_storage("cpu", "sqlos::g_cpu", registers);
  }

  CodegenResult run(const std::vector<sql::Statement>& statements);

 private:
  // --- refusal / identifiers ------------------------------------------------
  [[noreturn]] void refuse(const std::string& what) {
    throw Refused{pos_, "not yet compiled: " + what};
  }
  [[noreturn]] void internal(const std::string& what) {
    throw Refused{pos_, "internal codegen error: " + what};
  }
  int next_id() { return id_++; }

  // --- storage registry -----------------------------------------------------
  std::string make_storage(const std::string& want);
  std::string emit_struct(const std::string& var, int nfields) const;
  const TableCG* cg_for(const std::string& name) const;
  // Points a system table at its runtime-header store (no struct emitted).
  void register_boot_storage(const std::string& key, const std::string& var,
                             const std::vector<std::string>& cols);

  // --- statements -----------------------------------------------------------
  std::string gen_statement(const sql::Statement& s);
  std::string do_create_table(const sql::CreateTableStatement& s);
  std::string do_create_view(const sql::CreateViewStatement& s);
  std::string do_drop(const sql::DropStatement& s);
  std::string do_alter(const sql::AlterTableStatement& s);
  std::string do_create_trigger(const sql::CreateTriggerStatement& s);

  std::string gen_select_stmt(const sql::SelectStatement& s);
  std::string gen_with(const sql::SelectStatement& s, const Consumer& to,
                       std::vector<std::string>* out_names = nullptr);
  std::string gen_select_core(const sql::SelectStatement& s, const Scope& outer,
                              const std::string& sink,
                              const Binding* preset = nullptr,
                              std::vector<std::string>* out_names = nullptr);
  // Announces a result set's column names to the host sink before its rows.
  std::string announce_header(const std::vector<std::string>& names);
  // Ends the result set with its statement (HeaderFn, ncols == 0).
  std::string end_result_set();
  SelectParts plan_select(const sql::SelectStatement& s, const Scope& outer,
                          const Binding* preset);
  static std::string render(const SelectParts& p, const Consumer& to);
  void plan_tail(const sql::SelectStatement& s, const Scope& sc,
                 SelectParts* p);

  std::string gen_insert(const sql::InsertStatement& s);
  std::string gen_update(const sql::UpdateStatement& s);
  std::string gen_delete(const sql::DeleteStatement& s);

  // --- expressions ----------------------------------------------------------
  std::string gen_expr(const sql::Expr& e, const Scope& sc);
  std::string gen_binary(const sql::Expr& e, const Scope& sc);
  std::string gen_case(const sql::Expr& e, const Scope& sc);
  std::string gen_call(const sql::Expr& e, const Scope& sc);
  std::string gen_aggregate(const sql::Expr& e, const Scope& sc);
  std::string gen_scalar_subquery(const sql::Expr& e, const Scope& sc);
  std::string resolve_column(const sql::Expr& e, const Scope& sc);

  // The binding a column reference belongs to; -1: none (NEW, or unknown).
  static int binding_of(const sql::Expr& ref, const Scope& sc);
  // The last of the scope's bindings an expression needs; -1: it needs none.
  static int last_binding(const sql::Expr& e, const Scope& sc);
  // The subquery reads something that can differ from one read to the next.
  bool reads_hardware(const sql::SelectStatement& s) const;
  bool reads_hardware(const sql::Expr& e) const;
  bool reads_hardware(const sql::TableRef& r) const;

  // --- shared building blocks ----------------------------------------------
  // AND-folds the conjuncts and wraps them in truth(); "" for an empty list.
  std::string cond_code(const std::vector<const sql::Expr*>& conj,
                        const Scope& sc);

  // Finds `column = expr` (or address BETWEEN a AND b) among top-level AND
  // conjuncts; the contract conjunct is removed from `rest`.
  struct HwContract {
    bool found = false;
    const sql::Expr* value = nullptr;  // "=" form: the column-free side
    const sql::Expr* low = nullptr;    // BETWEEN form
    const sql::Expr* high = nullptr;
    std::vector<const sql::Expr*> rest;
  };
  HwContract extract_contract(const sql::Expr* where, const HwRel& rel,
                              const std::string& column, bool allow_between);
  // The same search over an already-split conjunct list, so a statement's
  // contracts can be peeled off one after another (port, then wait).
  HwContract extract_contract(const std::vector<const sql::Expr*>& all,
                              const HwRel& rel, const std::string& column,
                              bool allow_between);

  // Emits one appended row for a user table (cells -> fields, NOT NULL traps).
  std::string store_row_code(const std::string& storage,
                             const std::vector<EffCol>& eff,
                             const std::vector<EffCol>& rest,
                             const std::vector<std::string>& cells);

  // Emits one row for a system-table INSERT target.
  std::string sys_row_code(const Table* t, const std::vector<EffCol>& eff,
                           const std::vector<std::string>& cells);

  std::string assemble() const;

  // --- state ----------------------------------------------------------------
  std::vector<SourcePos> positions_;
  SourcePos pos_{1, 1};
  int stmt_index_ = 0;
  int id_ = 0;

  Catalog catalog_;
  std::map<std::string, std::string> table_var_;  // lower name -> storage var
  std::map<std::string, TableCG> storage_;        // var -> schema (permanent)
  std::set<std::string> storage_names_;
  std::vector<std::pair<std::string, int>> worklists_;  // var, nfields
  std::vector<std::string> bodies_;

  // Where a scalar subquery of the statement being generated is evaluated
  // once, before its rows (null: in place). Besides being cheaper, this is
  // what keeps a statement from seeing its own changes.
  std::string* hoist_ = nullptr;

  // The query whose select list is being generated, when it aggregates.
  struct AggregateContext {
    std::string declare;     // one Agg for each call
    std::string accumulate;  // run for every input row
    std::string group;       // GROUP BY: the variable that has the group
    std::vector<std::pair<const sql::Expr*, std::string>> keys;
  };
  AggregateContext* aggregate_ = nullptr;

  // Set while a select list is generated: where row_number() counts.
  struct NumberContext {
    std::string* declare;
    std::string* count;
  };
  NumberContext* number_ = nullptr;

  bool same_expr(const sql::Expr& a, const sql::Expr& b, const Scope& sc);
  void index_join(const std::vector<const sql::Expr*>& conditions,
                  const Scope& sc, const std::string& storage,
                  const std::string& loop, std::string* pre,
                  std::string* open);

  struct Trigger {
    std::string when;                // "" = always
    std::vector<std::string> steps;  // one function body each
  };
  std::vector<Trigger> triggers_;
  std::string recursive_name_;  // the CTE whose recursive term is planned
  bool in_trigger_ = false;
};

// Sets a variable for as long as it lives.
template <typename T>
class Scoped {
 public:
  Scoped(T* variable, T value) : variable_(variable), saved_(*variable) {
    *variable = value;
  }
  ~Scoped() { *variable_ = saved_; }
  Scoped(const Scoped&) = delete;
  Scoped& operator=(const Scoped&) = delete;

 private:
  T* variable_;
  T saved_;
};

// ------------------------------------------------------------- entry point ---

CodegenResult Generator::run(const std::vector<sql::Statement>& statements) {
  CodegenResult result;
  try {
    for (std::size_t i = 0; i < statements.size(); ++i) {
      stmt_index_ = static_cast<int>(i);
      id_ = 0;
      pos_ = i < positions_.size() ? positions_[i] : SourcePos{1, 1};
      bodies_.push_back(gen_statement(statements[i]));
    }
    result.code = assemble();
  } catch (const Refused& r) {
    result.errors.push_back({r.pos, r.message});
  }
  return result;
}

std::string Generator::make_storage(const std::string& want) {
  const std::string base = "st_" + sanitize(want);
  std::string name = base;
  int n = 2;
  while (!storage_names_.insert(name).second) {
    name = base + "_" + std::to_string(n++);
  }
  return name;
}

std::string Generator::emit_struct(const std::string& var, int nfields) const {
  std::string out = "struct " + var + "_t {\n  sqlos::u32 count;\n";
  for (int i = 0; i < nfields; ++i) {
    out += "  sqlos::Value c" + std::to_string(i) + "[SQLOS_TABLE_CAP];\n";
  }
  out += "};\n" + var + "_t " + var + ";\n\n";
  return out;
}

const TableCG* Generator::cg_for(const std::string& name) const {
  const auto it = table_var_.find(lower(name));
  if (it == table_var_.end()) return nullptr;
  const auto sit = storage_.find(it->second);
  return sit == storage_.end() ? nullptr : &sit->second;
}

void Generator::register_boot_storage(const std::string& key,
                                      const std::string& var,
                                      const std::vector<std::string>& cols) {
  TableCG cg;
  cg.key = key;
  cg.storage = var;
  cg.runtime = true;
  for (std::size_t i = 0; i < cols.size(); ++i) {
    cg.columns.push_back({cols[i], static_cast<int>(i)});
  }
  cg.field_count = static_cast<int>(cols.size());
  table_var_[key] = var;
  storage_[var] = std::move(cg);
}

// ------------------------------------------------------------ DDL -----------

std::string Generator::do_create_table(const sql::CreateTableStatement& s) {
  const std::string key = lower(s.name);
  const bool exists =
      catalog_.find(s.name) != nullptr || catalog_.has_index(s.name);
  if (exists) {
    if (s.if_not_exists) return "";
    internal("table " + q(s.name) + " already exists");
  }

  Table t;
  t.name = s.name;

  std::string app;
  std::string select_code;
  std::vector<std::string> names;
  if (s.select != nullptr) {
    // CREATE TABLE ... AS SELECT: column names come from the query output.
    app = "app" + std::to_string(next_id()) + "_";
    select_code = gen_select_core(*s.select, Scope{}, app, nullptr, &names);
  } else {
    for (const sql::ColumnDef& def : s.columns) names.push_back(def.name);
  }
  if (names.empty()) {
    internal("CREATE TABLE " + q(s.name) + " produces no columns");
  }

  TableCG cg;
  cg.key = key;
  cg.storage = make_storage(key);
  cg.view = false;
  for (std::size_t i = 0; i < names.size(); ++i) {
    ColInfo ci;
    ci.name = lower(names[i]);
    ci.idx = static_cast<int>(i);
    if (s.select == nullptr) ci.not_null = col_def_not_null(s.columns[i]);
    cg.columns.push_back(ci);

    Column col;
    col.name = names[i];
    if (s.select == nullptr) {
      Type ty = Type::Unknown;
      if (!s.columns[i].type_name.empty()) {
        (void)type_from_name(s.columns[i].type_name, &ty);
      }
      col.type = ty;
      col.not_null = ci.not_null;
    }
    t.columns.push_back(col);
  }
  cg.field_count = static_cast<int>(names.size());
  if (!catalog_.insert(t)) internal("table " + q(s.name) + " already exists");
  table_var_[key] = cg.storage;
  storage_[cg.storage] = cg;

  std::string body = cg.storage + ".count = 0;\n";
  if (s.select != nullptr) {
    // Rows flow through an append sink into the fresh table.
    std::vector<EffCol> eff;
    std::vector<std::string> cells;
    for (std::size_t i = 0; i < names.size(); ++i) {
      EffCol e;
      e.field = static_cast<int>(i);
      e.not_null = false;
      eff.push_back(e);
      cells.push_back("r_->cells[" + std::to_string(i) + "]");
    }
    body += "{\n";
    body += "  sqlos::Sink " + app + ";\n";
    body += "  " + app + ".fn = [](void* c_, const sqlos::Row* r_) {\n";
    body += "    (void)c_;\n";
    body += indent(store_row_code(cg.storage, eff, {}, cells), "    ");
    body += "  };\n";
    body += "  " + app + ".hdr = nullptr;\n";
    body += "  " + app + ".ctx = nullptr;\n";
    body += select_code;
    body += "}\n";
  }
  return body;
}

std::string Generator::do_create_view(const sql::CreateViewStatement& s) {
  const std::string key = lower(s.name);
  const Table* existing = catalog_.find(s.name);
  const bool index_clash = catalog_.has_index(s.name);
  if (existing != nullptr || index_clash) {
    const bool replaceable = s.or_replace && existing != nullptr &&
                             existing->kind == TableKind::View && !index_clash;
    if (!replaceable) {
      if (s.if_not_exists) return "";
      internal("view " + q(s.name) + " already exists");
    }
  }
  // The view's query is never planned here (SELECT from a view is refused
  // later); only its existence matters for name resolution.
  Table v;
  v.name = s.name;
  v.kind = TableKind::View;
  if (!catalog_.insert(v, s.or_replace)) {
    internal("view " + q(s.name) + " already exists");
  }
  TableCG cg;
  cg.key = key;
  cg.storage = make_storage(key);
  cg.view = true;
  table_var_[key] = cg.storage;
  storage_[cg.storage] = cg;
  return "";
}

std::string Generator::do_drop(const sql::DropStatement& s) {
  if (lower(s.object_type) == "index") return "";
  for (const std::string& name : s.names) {
    table_var_.erase(lower(name));
    // The storage entry stays: earlier statements still reference its struct.
    catalog_.erase(name);
  }
  return "";
}

std::string Generator::do_alter(const sql::AlterTableStatement& s) {
  const std::string key = lower(s.table);
  const auto vit = table_var_.find(key);
  if (vit == table_var_.end()) return "";  // unknown (validator errored) or IF EXISTS
  Table* t = catalog_.find_mut(s.table);
  if (t == nullptr) internal("table " + q(s.table) + " not in catalog");
  if (t->system()) internal("system table " + q(s.table) + " cannot be altered");
  TableCG* cg = &storage_[vit->second];

  switch (s.action) {
    case sql::AlterTableStatement::Action::AddColumn: {
      const std::string cname = lower(s.column.name);
      for (const ColInfo& c : cg->columns) {
        if (c.name == cname) internal("column " + q(s.column.name) + " already exists");
      }
      ColInfo ci;
      ci.name = cname;
      ci.idx = cg->field_count;
      ci.not_null = col_def_not_null(s.column);
      cg->columns.push_back(ci);
      cg->field_count++;
      Column col;
      col.name = s.column.name;
      col.not_null = ci.not_null;
      t->columns.push_back(col);
      break;
    }
    case sql::AlterTableStatement::Action::DropColumn: {
      const std::string cname = lower(s.column_name);
      const auto it = std::find_if(
          t->columns.begin(), t->columns.end(),
          [&](const Column& c) { return lower(c.name) == cname; });
      if (it != t->columns.end()) t->columns.erase(it);
      // The storage field stays allocated (indices are stable).
      cg->columns.erase(std::remove_if(cg->columns.begin(), cg->columns.end(),
                                       [&](const ColInfo& c) {
                                         return c.name == cname;
                                       }),
                        cg->columns.end());
      break;
    }
    case sql::AlterTableStatement::Action::RenameTable: {
      if (catalog_.find(s.new_name) != nullptr ||
          catalog_.has_index(s.new_name)) {
        internal("table " + q(s.new_name) + " already exists");
      }
      Table moved = std::move(*t);
      catalog_.erase(s.table);
      moved.name = s.new_name;
      if (!catalog_.insert(std::move(moved))) {
        internal("table " + q(s.new_name) + " already exists");
      }
      const std::string var = vit->second;
      table_var_.erase(key);
      table_var_[lower(s.new_name)] = var;
      storage_[var].key = lower(s.new_name);
      break;
    }
    case sql::AlterTableStatement::Action::RenameColumn: {
      const std::string from = lower(s.column_name);
      const std::string to = lower(s.new_name);
      const auto it = std::find_if(
          t->columns.begin(), t->columns.end(),
          [&](const Column& c) { return lower(c.name) == from; });
      if (it == t->columns.end()) break;  // IF EXISTS (validator allowed it)
      for (const Column& c : t->columns) {
        if (&c != &*it && lower(c.name) == to) {
          internal("column " + q(s.new_name) + " already exists");
        }
      }
      it->name = s.new_name;
      for (ColInfo& c : cg->columns) {
        if (c.name == from) {
          c.name = to;
          break;
        }
      }
      break;
    }
  }
  return "";
}

std::string Generator::do_create_trigger(
    const sql::CreateTriggerStatement& s) {
  const Table* t = catalog_.find(s.table);
  if (t == nullptr) internal("unknown table " + q(s.table));
  if (t->sys != SystemClass::Interrupt) {
    refuse("trigger on table " + q(t->name) + " (only on 'interrupt')");
  }
  Trigger trigger;
  const Scoped<bool> in_trigger(&in_trigger_, true);
  if (s.when) trigger.when = "sqlos::truth(" + gen_expr(*s.when, Scope{}) + ")";
  for (const sql::TriggerStep& step : s.body) {
    pos_ = SourcePos{step.line, step.column};
    id_ = 0;
    trigger.steps.push_back(std::visit(
        [&](const auto& statement) {
          return gen_statement(sql::Statement(statement));
        },
        step.statement));
  }
  triggers_.push_back(std::move(trigger));
  return "";
}

// ------------------------------------------------------------ SELECT --------

int Generator::binding_of(const sql::Expr& ref, const Scope& sc) {
  const std::string name = lower(ref.parts.back());
  for (std::size_t i = 0; i < sc.bindings.size(); ++i) {
    const Binding& b = sc.bindings[i];
    if (ref.parts.size() >= 2) {
      if (b.key == lower(ref.parts[ref.parts.size() - 2])) {
        return static_cast<int>(i);
      }
      continue;
    }
    for (const auto& col : b.cols) {
      if (col.first == name) return static_cast<int>(i);
    }
  }
  return -1;
}

int Generator::last_binding(const sql::Expr& e, const Scope& sc) {
  int last = -1;
  visit_columns(e, [&](const sql::Expr& ref) {
    last = std::max(last, binding_of(ref, sc));
  });
  return last;
}

bool Generator::reads_hardware(const sql::TableRef& r) const {
  if (r.kind == sql::TableRef::Kind::Join) {
    return (r.left && reads_hardware(*r.left)) ||
           (r.right && reads_hardware(*r.right)) ||
           (r.on && reads_hardware(*r.on));
  }
  if (r.subquery) return reads_hardware(*r.subquery);
  const Table* t = catalog_.find(r.name);
  return t != nullptr &&
         (t->sys == SystemClass::IoRead || t->sys == SystemClass::Memory ||
          t->sys == SystemClass::Phys);
}

bool Generator::reads_hardware(const sql::Expr& e) const {
  if (e.subquery && reads_hardware(*e.subquery)) return true;
  for (const sql::ExprPtr& a : e.args) {
    if (a && reads_hardware(*a)) return true;
  }
  for (const sql::ExprPtr& r : e.results) {
    if (r && reads_hardware(*r)) return true;
  }
  return (e.operand && reads_hardware(*e.operand)) ||
         (e.else_result && reads_hardware(*e.else_result));
}

bool Generator::reads_hardware(const sql::SelectStatement& s) const {
  for (const sql::TableRef& r : s.from) {
    if (reads_hardware(r)) return true;
  }
  for (const sql::SelectItem& item : s.columns) {
    if (reads_hardware(item.expr)) return true;
  }
  for (const std::vector<sql::Expr>& row : s.value_rows) {
    for (const sql::Expr& e : row) {
      if (reads_hardware(e)) return true;
    }
  }
  for (const sql::OrderByItem& item : s.order_by) {
    if (reads_hardware(item.expr)) return true;
  }
  return (s.where && reads_hardware(*s.where)) ||
         (s.limit && reads_hardware(*s.limit)) ||
         (s.offset && reads_hardware(*s.offset));
}

std::string Generator::gen_statement(const sql::Statement& s) {
  if (const auto* p = std::get_if<sql::SelectStatement>(&s)) {
    return gen_select_stmt(*p);
  }
  if (const auto* p = std::get_if<sql::InsertStatement>(&s)) {
    return gen_insert(*p);
  }
  if (const auto* p = std::get_if<sql::UpdateStatement>(&s)) {
    return gen_update(*p);
  }
  if (const auto* p = std::get_if<sql::DeleteStatement>(&s)) {
    return gen_delete(*p);
  }
  if (const auto* p = std::get_if<sql::CreateTableStatement>(&s)) {
    return do_create_table(*p);
  }
  if (std::get_if<sql::CreateIndexStatement>(&s)) return "";  // no runtime form
  if (const auto* p = std::get_if<sql::CreateViewStatement>(&s)) {
    return do_create_view(*p);
  }
  if (const auto* p = std::get_if<sql::DropStatement>(&s)) return do_drop(*p);
  if (const auto* p = std::get_if<sql::AlterTableStatement>(&s)) {
    return do_alter(*p);
  }
  if (std::get_if<sql::TransactionStatement>(&s)) {
    refuse("transaction control");
  }
  if (const auto* p = std::get_if<sql::CreateTriggerStatement>(&s)) {
    return do_create_trigger(*p);
  }
  internal("unknown statement kind");
}

std::string Generator::gen_select_stmt(const sql::SelectStatement& s) {
  std::vector<std::string> names;
  std::string body;
  if (!s.with.empty()) {
    body = gen_with(s, Consumer{"sink", nullptr}, &names);
  } else {
    body = gen_select_core(s, Scope{}, "sink", nullptr, &names);
  }
  return announce_header(names) + body + end_result_set();
}

std::string Generator::announce_header(const std::vector<std::string>& names) {
  if (names.empty()) return "";
  const std::string id = "hdr" + std::to_string(next_id()) + "_";
  std::string c;
  c += "{\n";
  // static: hosts may keep the pointers past the callback (they hand the
  // table back at the next header), so the names must outlive the call.
  c += "  static const char* " + id + "[] = {";
  for (std::size_t i = 0; i < names.size(); ++i) {
    if (i != 0) c += ", ";
    c += c_string(names[i]);
  }
  c += "};\n";
  c += "  if (sink.hdr != nullptr) sink.hdr(sink.ctx, " + id + ", " +
       std::to_string(names.size()) + ");\n";
  c += "}\n";
  return c;
}

std::string Generator::end_result_set() {
  // Every top-level result set ends with its statement. Hosts buffer rows
  // to size the columns and print the whole table on this signal; internal
  // sinks (CTE worklists, INSERT ... SELECT) have no header callback, so
  // the guard skips them.
  return "if (sink.hdr != nullptr) sink.hdr(sink.ctx, nullptr, 0);\n";
}

std::string Generator::gen_select_core(const sql::SelectStatement& s,
                                       const Scope& outer,
                                       const std::string& sink,
                                       const Binding* preset,
                                       std::vector<std::string>* out_names) {
  SelectParts p = plan_select(s, outer, preset);
  if (out_names != nullptr) *out_names = p.names;
  return render(p, Consumer{sink, nullptr});
}

std::string Generator::render(const SelectParts& p, const Consumer& to) {
  // Hands one finished row to the sink, if LIMIT and OFFSET let it through.
  const auto emit = [&](const std::vector<std::string>& row) {
    std::string code;
    if (!p.left.empty()) {
      code += "if (" + p.skip + " > 0) {\n  --" + p.skip + ";\n} else if (" +
              p.left + " > 0) ";
    }
    code += "{\n";
    if (!p.left.empty()) code += "  --" + p.left + ";\n";
    if (to.direct) {
      std::vector<std::string> cells;
      for (std::size_t k = 0; k < row.size(); ++k) {
        cells.push_back("cell" + std::to_string(k) + "_");
        code += "  const sqlos::Value " + cells.back() + " = " + row[k] + ";\n";
      }
      code += indent(to.direct(cells), "  ");
    } else {
      code += "  sqlos::Row row_;\n";
      code += "  row_.count = " + std::to_string(row.size()) + ";\n";
      for (std::size_t k = 0; k < row.size(); ++k) {
        code += "  row_.cells[" + std::to_string(k) + "] = " + row[k] + ";\n";
      }
      code += "  " + to.sink + ".fn(" + to.sink + ".ctx, &row_);\n";
    }
    code += "}\n";
    return code;
  };
  // ORDER BY: the row and its keys wait in the buffer instead.
  const auto collect = [&](const std::vector<std::string>& row,
                           const std::vector<std::string>& keys) {
    const std::string& b = p.buffer;
    std::string code = "if (" + b + ".count >= SQLOS_TABLE_CAP) sqlos::trap();\n";
    std::size_t field = 0;
    for (const std::vector<std::string>* cells : {&row, &keys}) {
      for (const std::string& cell : *cells) {
        code += b + ".c" + std::to_string(field++) + "[" + b + ".count] = " +
                cell + ";\n";
      }
    }
    return code + "++" + b + ".count;\n";
  };

  std::string code;
  if (!p.pre.empty()) code += "{\n" + p.pre;
  if (!p.buffer.empty()) code += p.buffer + ".count = 0;\n";
  std::string closers;
  for (const ScanLevel& level : p.levels) {
    code += level.open;
    closers += "}\n";
    if (!level.cond.empty()) {
      code += "if (" + level.cond + ") {\n";
      closers += "}\n";
    }
  }
  code += p.head;
  if (!p.cond_open.empty()) code += p.cond_open;
  if (p.aggregate) {
    code += p.accumulate;
  } else {
    code += p.number;
    for (std::size_t i = 0; i < p.rows.size(); ++i) {
      code += p.buffer.empty() ? emit(p.rows[i])
                               : collect(p.rows[i], p.key_rows[i]);
    }
  }
  if (!p.cond_open.empty()) code += "}\n";
  code += p.tail;
  code += closers;
  if (p.aggregate) {
    code += p.groups;
    if (!p.having.empty()) code += "if (" + p.having + ") {\n";
    code += p.number;
    code += p.buffer.empty() ? emit(p.rows[0])
                             : collect(p.rows[0], p.key_rows[0]);
    if (!p.having.empty()) code += "}\n";
    if (!p.groups.empty()) code += "}\n";
  }
  if (!p.buffer.empty()) {
    const std::string& b = p.buffer;
    const std::size_t width = p.rows[0].size();
    code += "{\n";
    code += "  static sqlos::u32 order_[SQLOS_TABLE_CAP];\n";
    code += "  static sqlos::u32 scratch_[SQLOS_TABLE_CAP];\n";
    code += "  sqlos::sort_rows(order_, scratch_, " + b +
            ".count, [](sqlos::u32 a_, sqlos::u32 b_) {\n";
    code += "    sqlos::i32 c_ = 0;\n";
    for (std::size_t k = 0; k < p.keys.size(); ++k) {
      const std::string field = b + ".c" + std::to_string(width + k);
      code += "    c_ = sqlos::order_cmp(" + field + "[a_], " + field +
              "[b_], " + bool_lit(p.keys[k].descending) + ", " +
              bool_lit(p.keys[k].nulls_first) + ");\n";
      code += "    if (c_ != 0) return c_ < 0;\n";
    }
    code += "    return false;\n";
    code += "  });\n";
    code += "  for (sqlos::u32 k_ = 0; k_ < " + b + ".count; ++k_) {\n";
    std::vector<std::string> cells;
    for (std::size_t k = 0; k < width; ++k) {
      cells.push_back(b + ".c" + std::to_string(k) + "[order_[k_]]");
    }
    code += indent(emit(cells), "    ");
    code += "  }\n";
    code += "}\n";
  }
  if (!p.pre.empty()) code += "}\n";
  return code;
}

std::string Generator::cond_code(const std::vector<const sql::Expr*>& conj,
                                 const Scope& sc) {
  if (conj.empty()) return "";
  std::string code = gen_expr(*conj.back(), sc);
  for (int i = static_cast<int>(conj.size()) - 2; i >= 0; --i) {
    code = "sqlos::v_and(" + gen_expr(*conj[static_cast<std::size_t>(i)], sc) +
           ", " + code + ")";
  }
  return "sqlos::truth(" + code + ")";
}

Generator::HwContract Generator::extract_contract(const sql::Expr* where,
                                                  const HwRel& rel,
                                                  const std::string& column,
                                                  bool allow_between) {
  HwContract c;
  if (where == nullptr) return c;
  std::vector<const sql::Expr*> all;
  collect_conjuncts(where, &all);
  return extract_contract(all, rel, column, allow_between);
}

Generator::HwContract Generator::extract_contract(
    const std::vector<const sql::Expr*>& all, const HwRel& rel,
    const std::string& column, bool allow_between) {
  HwContract c;

  // Pass 1: column = expr / expr = column, where the other side needs no row
  // of the same relation (the hardware locals do not exist yet while the
  // contract is evaluated; those of the loops around it do).
  for (const sql::Expr* e : all) {
    if (e->kind != K::Binary || e->name != "=" || e->args.size() != 2) continue;
    const sql::Expr* other = nullptr;
    if (rel.is(e->args[0].get(), column)) {
      if (!rel.reads_any(*e->args[1])) other = e->args[1].get();
    } else if (rel.is(e->args[1].get(), column)) {
      if (!rel.reads_any(*e->args[0])) other = e->args[0].get();
    }
    if (other == nullptr) continue;
    c.found = true;
    c.value = other;
    for (const sql::Expr* r : all) {
      if (r != e) c.rest.push_back(r);
    }
    return c;
  }

  // Pass 2: address BETWEEN low AND high (positive form only).
  if (allow_between) {
    for (const sql::Expr* e : all) {
      if (e->kind != K::Between || e->negated || e->args.size() < 3) continue;
      if (!rel.is(e->args[0].get(), column)) continue;
      if (rel.reads_any(*e->args[1]) || rel.reads_any(*e->args[2])) continue;
      c.found = true;
      c.low = e->args[1].get();
      c.high = e->args[2].get();
      for (const sql::Expr* r : all) {
        if (r != e) c.rest.push_back(r);
      }
      return c;
    }
  }
  // No contract: every conjunct is an ordinary filter. Callers that require
  // one refuse on `found`, so only optional contracts (`wait`) reach here,
  // and they must not lose their conditions.
  c.rest = all;
  return c;
}

// The tables of a FROM clause in source order, and the conditions of its
// inner joins, which are WHERE conditions written elsewhere.
void flatten_from(const sql::TableRef& r,
                  std::vector<const sql::TableRef*>* tables,
                  std::vector<const sql::Expr*>* conditions,
                  std::string* unsupported) {
  if (r.kind != sql::TableRef::Kind::Join) {
    tables->push_back(&r);
    return;
  }
  const std::string type = upper(r.join_type);
  for (const char* outer : {"LEFT", "RIGHT", "FULL"}) {
    if (type.find(outer) != std::string::npos) {
      *unsupported = std::string(outer) + " JOIN";
    }
  }
  if (r.natural) *unsupported = "NATURAL JOIN";
  if (!r.using_columns.empty()) *unsupported = "JOIN ... USING";
  if (r.left) flatten_from(*r.left, tables, conditions, unsupported);
  if (r.right) flatten_from(*r.right, tables, conditions, unsupported);
  if (r.on) collect_conjuncts(r.on.get(), conditions);
}

bool is_aggregate_name(const std::string& fn) {
  return fn == "count" || fn == "sum" || fn == "avg" || fn == "min" ||
         fn == "max";
}

// The expression calls an aggregate of its own query (not of a subquery's).
bool has_aggregate(const sql::Expr& e) {
  if (e.kind == K::FunctionCall && !e.parts.empty() && e.over == nullptr &&
      is_aggregate_name(lower(e.parts.back()))) {
    return true;
  }
  for (const sql::ExprPtr& a : e.args) {
    if (a && has_aggregate(*a)) return true;
  }
  for (const sql::ExprPtr& r : e.results) {
    if (r && has_aggregate(*r)) return true;
  }
  return (e.operand && has_aggregate(*e.operand)) ||
         (e.else_result && has_aggregate(*e.else_result));
}

bool has_subquery(const sql::Expr& e) {
  if (e.subquery != nullptr || e.over != nullptr) return true;
  for (const auto* list : {&e.args, &e.results}) {
    for (const sql::ExprPtr& a : *list) {
      if (a && has_subquery(*a)) return true;
    }
  }
  return (e.operand && has_subquery(*e.operand)) ||
         (e.else_result && has_subquery(*e.else_result));
}

// Whether two expressions are the same one, written differently at most in
// how their columns are qualified.
bool Generator::same_expr(const sql::Expr& a, const sql::Expr& b,
                          const Scope& sc) {
  if (a.kind != b.kind || has_subquery(a) || has_subquery(b)) return false;
  if (a.kind == K::ColumnRef) {
    if (binding_of(a, sc) < 0 || binding_of(b, sc) < 0) return false;
    const Scoped<AggregateContext*> plain(&aggregate_, nullptr);
    return resolve_column(a, sc) == resolve_column(b, sc);
  }
  if (a.literal != b.literal || a.name != b.name ||
      lower(join_dot(a.parts)) != lower(join_dot(b.parts)) ||
      a.type_name != b.type_name || a.negated != b.negated ||
      a.distinct != b.distinct || a.star != b.star) {
    return false;
  }
  const auto same = [&](const sql::ExprPtr& x, const sql::ExprPtr& y) {
    if (!x || !y) return !x && !y;
    return same_expr(*x, *y, sc);
  };
  const auto all = [&](const std::vector<sql::ExprPtr>& x,
                       const std::vector<sql::ExprPtr>& y) {
    if (x.size() != y.size()) return false;
    for (std::size_t i = 0; i < x.size(); ++i) {
      if (!same(x[i], y[i])) return false;
    }
    return true;
  };
  return all(a.args, b.args) && all(a.results, b.results) &&
         same(a.operand, b.operand) && same(a.else_result, b.else_result);
}

// A loop inside another one, whose table has to equal something known by
// then: only the rows that do are walked, by an index made when it is first
// needed. The conditions are still tested, so this changes nothing but time.
void Generator::index_join(const std::vector<const sql::Expr*>& conditions,
                           const Scope& sc, const std::string& storage,
                           const std::string& loop, std::string* pre,
                           std::string* open) {
  std::vector<std::string> cols;
  std::vector<std::string> keys;
  const std::string suffix = "[" + loop + "]";
  const auto own = [&](const sql::Expr& e) {
    // The storage's column if `e` is one of this loop's, or "".
    if (e.kind != K::ColumnRef || binding_of(e, sc) < 0) return std::string();
    const std::string code = resolve_column(e, sc);
    if (code.size() <= suffix.size() ||
        code.compare(code.size() - suffix.size(), suffix.size(), suffix) != 0) {
      return std::string();
    }
    return code.substr(0, code.size() - suffix.size());
  };
  for (const sql::Expr* e : conditions) {
    if (e->kind != K::Binary || e->name != "=" || cols.size() == 8 ||
        has_subquery(*e)) {
      continue;
    }
    for (int side = 0; side < 2; ++side) {
      const std::string col = own(*e->args[static_cast<std::size_t>(side)]);
      if (col.empty()) continue;
      const sql::Expr& other = *e->args[static_cast<std::size_t>(1 - side)];
      bool inner = false;
      visit_columns(other, [&](const sql::Expr& ref) {
        if (!own(ref).empty()) inner = true;
      });
      if (inner) continue;
      cols.push_back(col);
      keys.push_back(gen_expr(other, sc));
      break;
    }
  }
  if (cols.empty()) return;
  const std::string jx = "jx" + std::to_string(next_id()) + "_";
  const std::string width = std::to_string(cols.size());
  *pre += "static sqlos::JoinIndex " + jx + ";\n";
  *pre += "bool " + jx + "built = false;\n";
  std::string code = "if (!" + jx + "built) {\n";
  code += "  const sqlos::Value* const cols_[] = {";
  for (std::size_t k = 0; k < cols.size(); ++k) {
    code += (k == 0 ? "" : ", ") + cols[k];
  }
  code += "};\n  " + jx + ".build(cols_, " + width + ", " + storage +
          ".count);\n  " + jx + "built = true;\n}\n";
  code += "const sqlos::Value " + jx + "key[] = {";
  for (std::size_t k = 0; k < keys.size(); ++k) {
    code += (k == 0 ? "" : ", ") + keys[k];
  }
  code += "};\nfor (sqlos::u32 " + loop + " = " + jx + ".first(" + jx +
          "key, " + width + "); " + loop + " != sqlos::kNoRow; " + loop +
          " = " + jx + ".next[" + loop + "]) {\n";
  *open = code;
}

SelectParts Generator::plan_select(const sql::SelectStatement& s,
                                   const Scope& outer, const Binding* preset) {
  SelectParts p;

  // Statement features outside the compiler's surface.
  if (!s.with.empty()) refuse("nested WITH clause");
  if (s.distinct || !s.distinct_on.empty()) refuse("DISTINCT");
  if (s.group_all) refuse("GROUP BY ALL");
  if (s.group_distinct) refuse("GROUP BY DISTINCT");
  if (!s.set_op.empty()) refuse("set operation " + s.set_op);
  if (preset != nullptr) {
    // They would apply to each step, not to the whole recursion.
    if (!s.order_by.empty()) refuse("ORDER BY in a recursive term");
    if (s.limit || s.offset) refuse("LIMIT in a recursive term");
  }

  // This query's subqueries are evaluated in its own prologue, and an
  // aggregate around it is not its business.
  const Scoped<std::string*> hoist(&hoist_, &p.pre);
  const Scoped<AggregateContext*> no_aggregate(&aggregate_, nullptr);
  const Scoped<NumberContext*> no_number(&number_, nullptr);

  Scope sc = outer;

  enum class Hw { None, IoRead, Memory };
  Hw hw = Hw::None;
  int hw_binding = -1;  // its index among sc.bindings
  HwRel hw_rel;
  const Table* sys_table = nullptr;
  std::string mem_img;
  std::string mem_addr_fn = "sqlos::mem_addr";
  std::string mem_load;  // empty: byte image via mem_img[mem_idx(...)]

  std::vector<const sql::Expr*> conditions;
  std::vector<int> level_of;  // binding -> its loop in p.levels (-1: none)

  // The row count is taken once: INSERT INTO t SELECT ... FROM t must not
  // walk into the rows it is adding.
  const auto scan = [&](const std::string& storage, const std::string& loop) {
    const std::string end = "n" + loop;
    level_of.push_back(static_cast<int>(p.levels.size()));
    p.levels.push_back({"for (sqlos::u32 " + loop + " = 0, " + end + " = " +
                            storage + ".count; " + loop + " < " + end + "; ++" +
                            loop + ") {\n",
                        "", storage, loop});
  };

  {
    std::vector<const sql::TableRef*> tables;
    std::string unsupported;
    for (const sql::TableRef& r : s.from) {
      flatten_from(r, &tables, &conditions, &unsupported);
    }
    if (!unsupported.empty()) refuse(unsupported);

    for (const sql::TableRef* table : tables) {
      const sql::TableRef& r = *table;
      if (preset != nullptr && r.kind == sql::TableRef::Kind::Table &&
          lower(r.name) == recursive_name_) {
        // The CTE itself: its row is the enclosing worklist loop's.
        sc.bindings.push_back(*preset);
        level_of.push_back(-1);
        continue;
      }
      if (r.kind == sql::TableRef::Kind::Subquery) refuse("subquery in FROM");
      if (r.kind == sql::TableRef::Kind::TableFunction) {
        refuse("table function in FROM");
      }
      Binding b;
      b.key = lower(r.alias.empty() ? r.name : r.alias);

      const CteInfo* cte = nullptr;
      for (const CteInfo& c : outer.ctes) {
        if (c.key == lower(r.name)) cte = &c;
      }
      const Table* t = cte != nullptr ? nullptr : catalog_.find(r.name);
      if (cte != nullptr) {
        const std::string loop = "i" + std::to_string(next_id()) + "_";
        for (const ColInfo& col : cte->cols) {
          b.cols.push_back(
              {col.name, ColSrc{true, cte->storage, col.idx, "", loop}});
        }
        scan(cte->storage, loop);
      } else if (t == nullptr) {
        internal("table " + q(r.name) + " not in catalog");
      } else if (t->kind == TableKind::View) {
        refuse("SELECT from view " + q(t->name));
      } else if (t->sys == SystemClass::IoWrite ||
                 t->sys == SystemClass::Cr3Write) {
        internal(q(t->name) + " accepts INSERT only");
      } else if (t->sys == SystemClass::IoRead ||
                 t->sys == SystemClass::Memory ||
                 t->sys == SystemClass::Phys) {
        if (hw != Hw::None) refuse("JOIN of two hardware tables");
        sys_table = t;
        hw_binding = static_cast<int>(sc.bindings.size());
        level_of.push_back(-1);
        hw_rel.key = b.key;
        if (t->sys == SystemClass::IoRead) {
          hw = Hw::IoRead;
          b.cols.push_back({"port", ColSrc{false, "", -1, "v_port", ""}});
          b.cols.push_back({"value", ColSrc{false, "", -1, "v_value", ""}});
          b.cols.push_back({"wait", ColSrc{false, "", -1, "v_wait", ""}});
        } else {
          hw = Hw::Memory;
          const std::string tn = lower(t->name);
          if (tn == "phys") {
            mem_addr_fn = "sqlos::phys_addr";
            mem_load = "sqlos::phys_load";
          } else if (tn == "virt_memory") {
            mem_addr_fn = "sqlos::virt_addr";
            mem_load = "sqlos::virt_load";
          } else {
            mem_img = tn == "volatile_memory" ? "sqlos::g_volatile_memory"
                                              : "sqlos::g_memory";
          }
          b.cols.push_back({"address", ColSrc{false, "", -1, "v_addr", ""}});
          b.cols.push_back({"value", ColSrc{false, "", -1, "v_value", ""}});
        }
        for (const auto& col : b.cols) hw_rel.columns.push_back(col.first);
      } else {
        const TableCG* cg = cg_for(t->name);
        if (cg == nullptr) internal("no storage for " + q(t->name));
        const std::string loop = "i" + std::to_string(next_id()) + "_";
        for (const ColInfo& col : cg->columns) {
          b.cols.push_back(
              {col.name, ColSrc{true, cg->storage, col.idx, "", loop}});
        }
        scan(cg->storage, loop);
      }

      // FROM x AS y (a, b) renames the visible column names positionally.
      for (std::size_t k = 0;
           k < r.column_aliases.size() && k < b.cols.size(); ++k) {
        b.cols[k].first = lower(r.column_aliases[k]);
      }
      sc.bindings.push_back(std::move(b));
    }
  }

  // --- WHERE ---------------------------------------------------------------
  // Every condition is tested at the outermost loop that has all it needs:
  // a join then skips a whole inner scan instead of filtering its rows. What
  // needs the hardware row, or no row at all, stays innermost.
  if (s.where) collect_conjuncts(s.where.get(), &conditions);
  std::vector<std::vector<const sql::Expr*>> at_level(p.levels.size());
  std::vector<const sql::Expr*> conj;
  for (const sql::Expr* e : conditions) {
    int level = -1;
    bool innermost = p.levels.empty();
    bool any = false;
    visit_columns(*e, [&](const sql::Expr& ref) {
      const int b = binding_of(ref, sc);
      if (b < 0) return;
      any = true;
      if (b == hw_binding) innermost = true;
      else level = std::max(level, level_of[static_cast<std::size_t>(b)]);
    });
    if (!any && hw != Hw::None) innermost = true;
    if (innermost) conj.push_back(e);
    else at_level[static_cast<std::size_t>(std::max(level, 0))].push_back(e);
  }
  for (std::size_t i = 0; i < at_level.size(); ++i) {
    p.levels[i].cond = cond_code(at_level[i], sc);
    // (A recursive term's prologue runs for each row, so it would be no use.)
    if (i > 0 && preset == nullptr) {
      index_join(at_level[i], sc, p.levels[i].storage, p.levels[i].loop,
                 &p.pre, &p.levels[i].open);
    }
  }

  std::string cond;
  if (hw == Hw::IoRead) {
    const HwContract c = extract_contract(conj, hw_rel, "port", false);
    if (!c.found || c.value == nullptr) {
      refuse("io read tables support only WHERE port = <expr>");
    }
    // The optional second contract: `wait = <expr>`, how many milliseconds
    // this read keeps re-reading its port while the rest of the WHERE holds
    // false. Absent, it is 0 — the single attempt a read has always made.
    const HwContract wc = extract_contract(c.rest, hw_rel, "wait", false);
    for (const sql::Expr* e : wc.rest) {
      if (hw_rel.reads(*e, "wait")) {
        refuse("io read tables support only WHERE wait = <expr>");
      }
    }
    // Split what is left: a conjunct that reads `value` can only be checked
    // after the read that produces `value`, everything else is the readiness
    // test and belongs in front of it (gating on the status *after* the data
    // byte was taken would certify a buffer the read has already emptied).
    std::vector<const sql::Expr*> pre;
    std::vector<const sql::Expr*> post;
    for (const sql::Expr* e : wc.rest) {
      (hw_rel.reads(*e, "value") ? post : pre).push_back(e);
    }

    const std::string pe = gen_expr(*c.value, sc);
    const std::string we =
        wc.value != nullptr ? gen_expr(*wc.value, sc)
                            : std::string("sqlos::Value::i(0)");
    p.head += "{\n";
    p.head += "  sqlos::Value vp_ = " + pe + ";\n";
    p.head += "  if (!vp_.is_null()) {\n";
    p.head += "    sqlos::u16 port_ = sqlos::io_port(vp_);\n";
    p.head += "    sqlos::Value v_port = sqlos::Value::i((sqlos::i64)port_);\n";
    p.head += "    sqlos::Value v_wait = " + we + ";\n";
    p.head += "    sqlos::i64 wait_ms_ = sqlos::io_wait(v_wait);\n";
    p.head += "    sqlos::u32 waited_ = 0;\n";
    p.head += "    sqlos::Value v_value = sqlos::Value::null();\n";
    p.head += "    bool take_ = false;\n";
    p.head += "    for (;;) {\n";
    p.head += "      take_ = " +
              (pre.empty() ? std::string("true") : cond_code(pre, sc)) + ";\n";
    p.head += "      if (take_) {\n";
    const int w = sys_table->io_width;
    const std::string in =
        w == 8 ? "sqlos::inb(port_)" : (w == 16 ? "sqlos::inw(port_)" : "sqlos::inl(port_)");
    p.head += "        v_value = sqlos::Value::i((sqlos::i64)" + in + ");\n";
    p.head += "        (void)v_port; (void)v_value;\n";  // may be unread
    // The value read has a say in whether this attempt was the one, too.
    if (!post.empty()) {
      p.head += "        take_ = " + cond_code(post, sc) + ";\n";
    }
    p.head += "      }\n";
    p.head += "      if (take_) {\n";
    // One attempt decides: the row, or the wait that has not run out yet.
    p.tail = "      }\n"
             "      if (take_ || wait_ms_ <= 0 || waited_ >= "
             "(sqlos::u32)wait_ms_) break;\n"
             "      sqlos::sleep_ms(1);\n"
             "      ++waited_;\n"
             "    }\n"
             "  }\n"
             "}\n";
  } else if (hw == Hw::Memory) {
    // phys is a qword table: its rows are the 8-aligned addresses, so a
    // range form has no meaningful stepping — only the = form compiles.
    const bool qword = sys_table->sys == SystemClass::Phys;
    const HwContract c = extract_contract(conj, hw_rel, "address", !qword);
    const std::string contract_msg =
        qword ? "phys tables support only WHERE address = <expr>"
              : std::string("memory tables support only WHERE address = "
                            "<expr> or address BETWEEN low AND high");
    if (!c.found) refuse(contract_msg);
    // How one word at an address expression is read for this table.
    const auto load_expr = [&](const std::string& av) -> std::string {
      if (!mem_load.empty()) {
        return "sqlos::Value::i((sqlos::i64)" + mem_load + "(" + av + "))";
      }
      return "sqlos::Value::i((sqlos::i64)" + mem_img +
             "[sqlos::mem_idx(" + av + ")])";
    };
    if (c.value != nullptr) {
      p.head += "{\n";
      p.head += "  sqlos::Value va_ = " + gen_expr(*c.value, sc) + ";\n";
      p.head += "  if (!va_.is_null()) {\n";
      p.head += "    sqlos::i64 addr_ = " + mem_addr_fn + "(va_);\n";
      p.head += "    sqlos::Value v_addr = sqlos::Value::i(addr_);\n";
      p.head += "    sqlos::Value v_value = " + load_expr("addr_") + ";\n";
      p.head += "    (void)v_addr; (void)v_value;\n";  // may be unread
      p.tail = "  }\n}\n";
    } else {
      p.head += "{\n";
      p.head += "  sqlos::Value lo_ = " + gen_expr(*c.low, sc) + ";\n";
      p.head += "  sqlos::Value hi_ = " + gen_expr(*c.high, sc) + ";\n";
      p.head += "  if (!lo_.is_null() && !hi_.is_null()) {\n";
      p.head += "    sqlos::i64 lo2_ = " + mem_addr_fn + "(lo_);\n";
      p.head += "    sqlos::i64 hi2_ = " + mem_addr_fn + "(hi_);\n";
      p.head += "    for (sqlos::i64 a_ = lo2_; a_ <= hi2_; ++a_) {\n";
      p.head += "      sqlos::Value v_addr = sqlos::Value::i(a_);\n";
      p.head += "      sqlos::Value v_value = " + load_expr("a_") + ";\n";
      p.head += "      (void)v_addr; (void)v_value;\n";  // may be unread
      p.tail = "    }\n  }\n}\n";
    }
    cond = cond_code(c.rest, sc);
  } else {
    cond = cond_code(conj, sc);
  }

  if (!cond.empty()) p.cond_open = "if (" + cond + ") {\n";

  // --- select list ----------------------------------------------------------
  if (s.is_values) {
    if (s.where) refuse("WHERE with VALUES");
    if (!s.from.empty()) refuse("FROM with VALUES");
    if (s.value_rows.empty()) internal("VALUES without rows");
    const std::size_t width = s.value_rows[0].size();
    p.names.assign(width, "?column?");
    for (const std::vector<sql::Expr>& row : s.value_rows) {
      if (row.size() != width) internal("VALUES rows of different widths");
      std::vector<std::string> cells;
      for (const sql::Expr& e : row) cells.push_back(gen_expr(e, sc));
      if (cells.size() > 64) refuse("rows with more than 64 columns");
      p.rows.push_back(std::move(cells));
    }
    plan_tail(s, sc, &p);
    return p;
  }

  AggregateContext aggregate;
  for (const sql::SelectItem& item : s.columns) {
    if (has_aggregate(item.expr)) p.aggregate = true;
  }
  if (!s.group_by.empty() || s.having) p.aggregate = true;
  if (p.aggregate && preset != nullptr) refuse("aggregate in a recursive term");
  if (!s.group_by.empty()) {
    const std::string id = std::to_string(next_id());
    const std::string width = std::to_string(s.group_by.size());
    aggregate.group = "g" + id + "_";
    std::string keys;
    for (std::size_t k = 0; k < s.group_by.size(); ++k) {
      // An output column's number or name is what that column is.
      const sql::Expr* key = &s.group_by[k];
      if (key->kind == K::Literal &&
          std::holds_alternative<long long>(key->literal)) {
        const long long at = std::get<long long>(key->literal);
        if (at < 1 || at > static_cast<long long>(s.columns.size())) {
          refuse("GROUP BY position after '*'");
        }
        key = &s.columns[static_cast<std::size_t>(at - 1)].expr;
      } else if (key->kind == K::ColumnRef && key->parts.size() == 1 &&
                 binding_of(*key, sc) < 0) {
        for (const sql::SelectItem& item : s.columns) {
          if (lower(item.alias) == lower(key->parts[0])) {
            key = &item.expr;
            break;
          }
        }
      }
      if (key->kind == K::Star) refuse("GROUP BY position of '*'");
      if (has_aggregate(*key)) refuse("aggregate function in GROUP BY");
      keys += (k == 0 ? "" : ", ") + gen_expr(*key, sc);
      aggregate.keys.push_back(
          {key, "gk" + id + "_[" + std::to_string(k) + "][" + aggregate.group +
                    "]"});
    }
    aggregate.declare = "static sqlos::Value gk" + id + "_[" + width +
                        "][SQLOS_TABLE_CAP];\nstatic sqlos::GroupIndex gx" +
                        id + "_;\ngx" + id + "_.clear();\n";
    aggregate.accumulate =
        "bool fresh_ = false;\nconst sqlos::Value key_[] = {" + keys +
        "};\nconst sqlos::u32 " + aggregate.group + " = gx" + id +
        "_.find(key_, " + width + ", gk" + id + "_, &fresh_);\n(void)" +
        aggregate.group + ";\n";
    p.groups = "for (sqlos::u32 " + aggregate.group + " = 0; " +
               aggregate.group + " < gx" + id + "_.count; ++" +
               aggregate.group + ") {\n";
  }
  if (p.aggregate) aggregate_ = &aggregate;  // undone with `no_aggregate`
  NumberContext number{&p.pre, &p.number};
  if (preset == nullptr) number_ = &number;  // undone with `no_number`

  std::vector<std::string> cells;
  for (const sql::SelectItem& item : s.columns) {
    const sql::Expr& e = item.expr;
    if (e.kind != K::Star) {
      p.names.push_back(item.alias.empty() ? derive_name(e) : item.alias);
      cells.push_back(gen_expr(e, sc));
      continue;
    }
    if (p.aggregate) refuse("'*' next to an aggregate function (GROUP BY)");
    if (sc.bindings.empty()) internal("asterisk without a FROM clause");
    const std::string qual = e.parts.empty() ? "" : lower(e.parts[0]);
    bool found = false;
    for (const Binding& b : sc.bindings) {
      if (!qual.empty() && b.key != qual) continue;
      found = true;
      for (const auto& col : b.cols) {
        p.names.push_back(col.first);
        cells.push_back(col_code(col.second));
      }
    }
    if (!found) internal("unknown table " + q(e.parts[0]) + " for '*'");
  }
  if (cells.size() > 64) refuse("rows with more than 64 columns");
  p.rows.push_back(std::move(cells));
  number_ = nullptr;
  if (s.having) {
    visit_columns(*s.having, [&](const sql::Expr& ref) {
      if (binding_of(ref, sc) < 0 && !(in_trigger_ && ref.parts.size() >= 2)) {
        refuse("HAVING over the output column " + q(join_dot(ref.parts)));
      }
    });
    p.having = cond_code({s.having.get()}, sc);
  }
  if (p.groups.empty()) aggregate_ = nullptr;
  plan_tail(s, sc, &p);
  aggregate_ = nullptr;
  p.pre += aggregate.declare;
  p.accumulate = aggregate.accumulate;
  return p;
}

// ORDER BY, LIMIT and OFFSET. The rows are already planned: the keys that
// name one of their columns take it from there.
void Generator::plan_tail(const sql::SelectStatement& s, const Scope& sc,
                          SelectParts* p) {
  if (!s.order_by.empty()) {
    if (p->aggregate && p->groups.empty()) {
      refuse("ORDER BY with an aggregate function");
    }
    p->key_rows.resize(p->rows.size());
    for (const sql::OrderByItem& item : s.order_by) {
      SortKey key;
      key.descending = item.descending;
      // PostgreSQL's default: NULL sorts as if larger than every value.
      const std::string nulls = upper(item.nulls);
      key.nulls_first = nulls.empty() ? item.descending : nulls == "FIRST";
      p->keys.push_back(key);

      // A position, an output column's name, or an expression over the input.
      // Input columns win over aliases, as in the validator.
      int position = -1;
      const sql::Expr& e = item.expr;
      if (e.kind == K::Literal && std::holds_alternative<long long>(e.literal)) {
        position = static_cast<int>(std::get<long long>(e.literal)) - 1;
      } else if (e.kind == K::ColumnRef && e.parts.size() == 1 &&
                 binding_of(e, sc) < 0) {
        for (std::size_t i = 0; i < p->names.size() && position < 0; ++i) {
          if (lower(p->names[i]) == lower(e.parts[0])) {
            position = static_cast<int>(i);
          }
        }
      }
      if (position >= static_cast<int>(p->names.size())) {
        internal("ORDER BY position out of range");
      }
      if (position < 0) {
        if (s.is_values) refuse("ORDER BY expression with VALUES");
        // An alias is only visible as a whole key, not inside a larger one.
        visit_columns(e, [&](const sql::Expr& ref) {
          if (binding_of(ref, sc) < 0 &&
              !(in_trigger_ && ref.parts.size() >= 2)) {
            refuse("ORDER BY expression over the output column " +
                   q(join_dot(ref.parts)));
          }
        });
      }
      for (std::size_t row = 0; row < p->rows.size(); ++row) {
        p->key_rows[row].push_back(
            position >= 0 ? p->rows[row][static_cast<std::size_t>(position)]
                          : gen_expr(e, sc));
      }
    }
    p->buffer = make_storage("o" + std::to_string(stmt_index_));
    worklists_.push_back(
        {p->buffer, static_cast<int>(p->rows[0].size() + p->keys.size())});
  }

  if (s.limit || s.offset) {
    const std::string id = std::to_string(next_id());
    p->left = "left" + id + "_";
    p->skip = "skip" + id + "_";
    // No row is in sight yet, so neither may use one.
    const auto count = [&](const sql::ExprPtr& e, const char* none) {
      return "sqlos::row_count_arg(" +
             (e ? gen_expr(*e, Scope{{}, sc.ctes}) : "sqlos::Value::null()") +
             ", " + none + ");\n";
    };
    const std::string left = count(s.limit, "sqlos::kI64Max");
    const std::string skip = count(s.offset, "0");
    p->pre += "sqlos::i64 " + p->left + " = " + left;
    p->pre += "sqlos::i64 " + p->skip + " = " + skip;
  }
}

std::string Generator::gen_with(const sql::SelectStatement& s,
                                const Consumer& to,
                                std::vector<std::string>* out_names) {
  if (s.with.size() > 1) refuse("multiple CTEs");
  const sql::CommonTableExpr& cte = s.with[0];
  if (!s.recursive) refuse("non-recursive CTE " + q(cte.name));
  if (cte.query == nullptr) internal("CTE " + q(cte.name) + " without a query");

  const sql::SelectStatement& inner = *cte.query;
  const sql::SelectStatement* anchor = &inner;
  const sql::SelectStatement* term = nullptr;
  if (!inner.set_op.empty()) {
    if (inner.set_op != "UNION" || !inner.set_all || inner.set_left == nullptr ||
        inner.set_right == nullptr) {
      refuse("recursive CTE written without UNION ALL");
    }
    // These belong to the recursion as a whole, which neither side is.
    if (!inner.order_by.empty()) refuse("ORDER BY on a recursive CTE");
    if (inner.limit || inner.offset) refuse("LIMIT on a recursive CTE");
    anchor = inner.set_left.get();
    term = inner.set_right.get();
  }

  // Materialize the anchor (or a plain body under WITH RECURSIVE).
  const std::string app = "app" + std::to_string(next_id()) + "_";
  const SelectParts ap = plan_select(*anchor, Scope{}, nullptr);
  if (ap.rows.empty()) internal("CTE " + q(cte.name) + " has an empty anchor");
  const std::size_t width = ap.rows[0].size();

  std::vector<std::string> names = cte.columns;
  if (names.empty()) names = ap.names;
  if (names.size() != width) {
    internal("CTE " + q(cte.name) + " column count mismatch");
  }
  std::vector<ColInfo> cols;
  for (std::size_t i = 0; i < names.size(); ++i) {
    ColInfo ci;
    ci.name = lower(names[i]);
    ci.idx = static_cast<int>(i);
    ci.not_null = false;
    cols.push_back(ci);
  }

  const std::string var =
      make_storage("w" + std::to_string(stmt_index_) + "_" + lower(cte.name));
  worklists_.push_back({var, static_cast<int>(width)});

  // Shared append sink: anchor and recursive term both push rows.
  std::string append;
  append += "if (" + var + ".count >= SQLOS_TABLE_CAP) sqlos::trap();\n";
  for (std::size_t k = 0; k < width; ++k) {
    append += var + ".c" + std::to_string(k) + "[" + var +
              ".count] = r_->cells[" + std::to_string(k) + "];\n";
  }
  append += "++" + var + ".count;\n";

  std::string code;
  code += var + ".count = 0;\n";  // a trigger comes here more than once
  code += "{\n";
  code += "  sqlos::Sink " + app + ";\n";
  code += "  " + app + ".fn = [](void* c_, const sqlos::Row* r_) {\n";
  code += "    (void)c_;\n";
  code += indent(append, "    ");
  code += "  };\n";
  code += "  " + app + ".hdr = nullptr;\n";
  code += "  " + app + ".ctx = nullptr;\n";
  code += render(ap, Consumer{app, nullptr});
  // The block stays open: the recursive term below shares the same sink.

  if (term != nullptr) {
    std::vector<const sql::TableRef*> tables;
    std::vector<const sql::Expr*> conditions;
    std::string unsupported;
    for (const sql::TableRef& r : term->from) {
      flatten_from(r, &tables, &conditions, &unsupported);
    }
    const sql::TableRef* self = nullptr;
    for (const sql::TableRef* r : tables) {
      if (r->kind == sql::TableRef::Kind::Table &&
          lower(r->name) == lower(cte.name)) {
        if (self != nullptr) refuse("recursive term scanning its CTE twice");
        self = r;
      }
    }
    if (self == nullptr) {
      refuse("recursive term must scan CTE " + q(cte.name));
    }
    const sql::TableRef& tref = *self;
    const Scoped<std::string> recursive(&recursive_name_, lower(cte.name));

    const std::string head = "head" + std::to_string(next_id()) + "_";
    const std::string cur = "cur" + std::to_string(next_id()) + "_";
    Binding preset;
    preset.key = lower(tref.alias.empty() ? tref.name : tref.alias);
    for (const ColInfo& col : cols) {
      preset.cols.push_back({col.name, ColSrc{true, var, col.idx, "", cur}});
    }
    for (std::size_t k = 0;
         k < tref.column_aliases.size() && k < preset.cols.size(); ++k) {
      preset.cols[k].first = lower(tref.column_aliases[k]);
    }

    code += "{\n";
    code += "  sqlos::u32 " + head + " = 0;\n";
    code += "  while (" + head + " < " + var + ".count) {\n";
    code += "    sqlos::u32 " + cur + " = " + head + ";\n";
    code += "    ++" + head + ";\n";
    code += render(plan_select(*term, Scope{}, &preset),
                   Consumer{app, nullptr});
    code += "  }\n";
    code += "}\n";
  }
  code += "}\n";  // end the anchor/term block: the sink dies here

  // The outer query scans the materialized worklist.
  Scope out;
  CteInfo ci;
  ci.key = lower(cte.name);
  ci.storage = var;
  ci.cols = cols;
  out.ctes.push_back(ci);
  sql::SelectStatement outer_s = s;  // copy: plan without the WITH clause
  outer_s.with.clear();
  const SelectParts outer_parts = plan_select(outer_s, out, nullptr);
  if (out_names != nullptr) *out_names = outer_parts.names;
  code += render(outer_parts, to);
  return code;
}

// ------------------------------------------------------------ INSERT --------

std::string Generator::store_row_code(const std::string& storage,
                                      const std::vector<EffCol>& eff,
                                      const std::vector<EffCol>& rest,
                                      const std::vector<std::string>& cells) {
  if (cells.size() != eff.size()) internal("INSERT cell/column mismatch");
  std::string c;
  c += "if (" + storage + ".count >= SQLOS_TABLE_CAP) sqlos::trap();\n";
  for (std::size_t k = 0; k < eff.size(); ++k) {
    const std::string slot = storage + ".c" + std::to_string(eff[k].field) +
                             "[" + storage + ".count]";
    c += slot + " = " +
         (in_trigger_ ? "sqlos::keep(" + cells[k] + ")" : cells[k]) + ";\n";
    if (eff[k].not_null) c += "if (" + slot + ".is_null()) sqlos::trap();\n";
  }
  for (const EffCol& e : rest) {
    const std::string slot =
        storage + ".c" + std::to_string(e.field) + "[" + storage + ".count]";
    c += slot + " = sqlos::Value::null();\n";
    if (e.not_null) c += "if (" + slot + ".is_null()) sqlos::trap();\n";
  }
  c += "++" + storage + ".count;\n";
  return c;
}

std::string Generator::sys_row_code(const Table* t,
                                    const std::vector<EffCol>& eff,
                                    const std::vector<std::string>& cells) {
  if (cells.size() != eff.size()) internal("INSERT cell/column mismatch");
  int pi = -1, vi = -1, ai = -1;
  for (std::size_t k = 0; k < eff.size(); ++k) {
    if (eff[k].sys_col == "port") pi = static_cast<int>(k);
    if (eff[k].sys_col == "value") vi = static_cast<int>(k);
    if (eff[k].sys_col == "address") ai = static_cast<int>(k);
  }
  if (t->sys == SystemClass::IoWrite) {
    if (pi < 0 || vi < 0) internal(q(t->name) + " INSERT without port/value");
    const int w = t->io_width;
    const std::string fn =
        w == 8 ? "sqlos::outb" : (w == 16 ? "sqlos::outw" : "sqlos::outl");
    const std::string cast =
        w == 8 ? "sqlos::u8" : (w == 16 ? "sqlos::u16" : "sqlos::u32");
    return fn + "(sqlos::io_port(" + cells[static_cast<std::size_t>(pi)] +
           "), (" + cast + ")sqlos::io_value(" +
           cells[static_cast<std::size_t>(vi)] + ", " + std::to_string(w) +
           "));\n";
  }
  if (t->sys == SystemClass::Cr3Write) {
    if (vi < 0) internal(q(t->name) + " INSERT without value");
    return "sqlos::cr3_write(sqlos::cr3_word(" +
           cells[static_cast<std::size_t>(vi)] + "));\n";
  }
  if (t->sys == SystemClass::Phys) {
    if (ai < 0 || vi < 0) {
      internal(q(t->name) + " INSERT without address/value");
    }
    return "sqlos::phys_store(sqlos::phys_addr(" +
           cells[static_cast<std::size_t>(ai)] + "), sqlos::phys_word(" +
           cells[static_cast<std::size_t>(vi)] + "));\n";
  }
  if (t->sys == SystemClass::Memory) {
    if (ai < 0 || vi < 0) internal(q(t->name) + " INSERT without address/value");
    const std::string addr = cells[static_cast<std::size_t>(ai)];
    const std::string val = cells[static_cast<std::size_t>(vi)];
    if (lower(t->name) == "virt_memory") {
      return "sqlos::virt_store(sqlos::virt_addr(" + addr +
             "), sqlos::mem_byte(" + val + "));\n";
    }
    const std::string img = lower(t->name) == "volatile_memory"
                                ? "sqlos::g_volatile_memory"
                                : "sqlos::g_memory";
    return img + "[sqlos::mem_idx(sqlos::mem_addr(" + addr +
           "))] = sqlos::mem_byte(" + val + ");\n";
  }
  internal("system row code for a user table");
}

std::string Generator::gen_insert(const sql::InsertStatement& s) {
  // WITH may stand before the INSERT or before its SELECT; it means the same.
  std::shared_ptr<sql::SelectStatement> query = s.select;
  if (!s.with.empty()) {
    if (query == nullptr) refuse("WITH clause on INSERT ... VALUES");
    if (!query->with.empty()) refuse("multiple CTEs");
    query = std::make_shared<sql::SelectStatement>(*query);
    query->with = s.with;
    query->recursive = s.recursive;
  }
  if (!s.insert_or.empty()) refuse("INSERT OR " + s.insert_or);
  if (s.upsert != nullptr) refuse("ON CONFLICT");
  if (!s.returning.empty()) refuse("RETURNING");

  const Table* t = catalog_.find(s.table);
  if (t == nullptr) internal("unknown table " + q(s.table));
  if (t->kind == TableKind::View) internal("INSERT into view " + q(s.table));
  if (select_only(t->sys) || t->sys == SystemClass::Cpu) {
    internal(q(t->name) + " does not accept INSERT");
  }
  if (s.default_values && t->system()) {
    refuse("DEFAULT VALUES on system tables");
  }
  if (!s.rows.empty() && s.select != nullptr) {
    internal("INSERT with both VALUES and SELECT");
  }

  // Effective columns (mirrors the validator's list).
  std::vector<EffCol> eff;
  std::vector<EffCol> rest;
  if (t->system()) {
    if (!s.columns.empty()) {
      for (const std::string& name : s.columns) {
        bool known = false;
        for (const Column& c : t->columns) {
          if (lower(c.name) == lower(name)) {
            known = true;
            break;
          }
        }
        if (!known) internal("unknown column " + q(name));
        EffCol e;
        e.sys_col = lower(name);
        eff.push_back(e);
      }
    } else {
      for (const Column& c : t->columns) {
        EffCol e;
        e.sys_col = lower(c.name);
        eff.push_back(e);
      }
    }
    bool has_port = false, has_value = false, has_address = false;
    for (const EffCol& e : eff) {
      if (e.sys_col == "port") has_port = true;
      if (e.sys_col == "value") has_value = true;
      if (e.sys_col == "address") has_address = true;
    }
    if (t->sys == SystemClass::IoWrite && !(has_port && has_value)) {
      internal(q(t->name) + " INSERT must specify both port and value");
    }
    if (t->sys == SystemClass::Memory || t->sys == SystemClass::Phys) {
      if (!(has_address && has_value)) {
        internal(q(t->name) + " INSERT must specify both address and value");
      }
    }
  } else {
    const TableCG* cg = cg_for(s.table);
    if (cg == nullptr) internal("no storage for " + q(s.table));
    if (s.default_values) {
      for (const ColInfo& col : cg->columns) {
        EffCol e;
        e.field = col.idx;
        e.not_null = col.not_null;
        rest.push_back(e);
      }
    } else if (!s.columns.empty()) {
      std::set<int> listed;
      for (const std::string& name : s.columns) {
        const ColInfo* col = nullptr;
        for (const ColInfo& c : cg->columns) {
          if (c.name == lower(name)) {
            col = &c;
            break;
          }
        }
        if (col == nullptr) internal("unknown column " + q(name));
        if (listed.count(col->idx)) {
          internal("duplicate column " + q(name) + " in INSERT");
        }
        listed.insert(col->idx);
        EffCol e;
        e.field = col->idx;
        e.not_null = col->not_null;
        eff.push_back(e);
      }
      for (const ColInfo& col : cg->columns) {
        if (listed.count(col.idx)) continue;
        EffCol e;
        e.field = col.idx;
        e.not_null = col.not_null;
        rest.push_back(e);
      }
    } else {
      for (const ColInfo& col : cg->columns) {
        EffCol e;
        e.field = col.idx;
        e.not_null = col.not_null;
        eff.push_back(e);
      }
    }
  }

  const std::string storage = t->system() ? std::string()
                                          : cg_for(s.table)->storage;
  auto emit_one = [&](const std::vector<std::string>& cells) -> std::string {
    if (t->system()) return sys_row_code(t, eff, cells);
    return store_row_code(storage, eff, rest, cells);
  };

  const auto check_width = [&](std::size_t width) {
    if (width != eff.size()) {
      internal("INSERT ... SELECT returns " + std::to_string(width) +
               " column(s) but " + std::to_string(eff.size()) + " targeted");
    }
  };
  std::string body;
  if (s.select != nullptr) {
    // The rows are stored where the query makes them: no sink in between.
    const Consumer store{"", emit_one};
    std::vector<std::string> out_names;
    if (query->with.empty()) {
      const SelectParts p = plan_select(*query, Scope{}, nullptr);
      out_names = p.names;
      check_width(out_names.size());
      body += render(p, store);
    } else {
      body += gen_with(*query, store, &out_names);
    }
  } else if (s.default_values) {
    body += emit_one({});
  } else {
    if (s.rows.empty()) internal("INSERT without rows");
    for (const std::vector<sql::Expr>& row : s.rows) {
      if (row.size() != eff.size()) {
        internal("INSERT row has " + std::to_string(row.size()) +
                 " value(s) but " + std::to_string(eff.size()) +
                 " column(s) are targeted");
      }
      std::vector<std::string> cells;
      for (const sql::Expr& cell : row) cells.push_back(gen_expr(cell, Scope{}));
      body += emit_one(cells);
    }
  }
  return body;
}

// ------------------------------------------------------------ UPDATE --------

std::string Generator::gen_update(const sql::UpdateStatement& s) {
  if (!s.with.empty()) refuse("WITH clause on UPDATE");
  if (!s.returning.empty()) refuse("RETURNING");

  const Table* t = catalog_.find(s.table);
  if (t == nullptr) internal("unknown table " + q(s.table));
  if (t->kind == TableKind::View) internal("UPDATE on view " + q(s.table));
  if (t->sys == SystemClass::IoRead || t->sys == SystemClass::IoWrite ||
      t->sys == SystemClass::Cr3Write || select_only(t->sys)) {
    internal(q(t->name) + " cannot be updated");
  }
  const std::string rel_key = lower(s.alias.empty() ? s.table : s.alias);

  if (t->sys == SystemClass::Memory || t->sys == SystemClass::Phys) {
    // Only `SET value = ... WHERE address = <expr>` compiles.
    const bool qword = t->sys == SystemClass::Phys;
    if (!s.from.empty()) refuse("UPDATE ... FROM on a hardware table");
    const HwContract c = extract_contract(
        s.where.get(), HwRel{rel_key, {"address", "value"}}, "address", false);
    if (!c.found || c.value == nullptr) {
      refuse(qword ? "UPDATE on phys supports only WHERE address = <expr>"
                   : "UPDATE on memory supports only WHERE address = <expr>");
    }
    const std::string tn = lower(t->name);
    std::string addr_fn = "sqlos::mem_addr";
    std::string img;
    std::string load;
    if (qword) {
      addr_fn = "sqlos::phys_addr";
      load = "sqlos::Value::i((sqlos::i64)sqlos::phys_load(addr_))";
    } else if (tn == "virt_memory") {
      addr_fn = "sqlos::virt_addr";
      load = "sqlos::Value::i((sqlos::i64)sqlos::virt_load(addr_))";
    } else {
      img = tn == "volatile_memory" ? "sqlos::g_volatile_memory"
                                    : "sqlos::g_memory";
      load = "sqlos::Value::i((sqlos::i64)" + img + "[sqlos::mem_idx(addr_)])";
    }

    Scope sc;
    Binding b;
    b.key = rel_key;
    b.cols.push_back({"address", ColSrc{false, "", -1, "v_addr", ""}});
    b.cols.push_back({"value", ColSrc{false, "", -1, "v_value", ""}});
    sc.bindings.push_back(b);

    const std::string addr_expr = gen_expr(*c.value, sc);
    const sql::Expr* set_value = nullptr;
    for (const auto& asg : s.assignments) {
      if (lower(asg.first) == "value" && asg.second) {
        set_value = asg.second.get();
      }
    }
    if (set_value == nullptr) internal("memory UPDATE without SET value");

    const std::string set_gen = gen_expr(*set_value, sc);
    std::string store;
    if (qword) {
      store = "sqlos::phys_store(addr_, sqlos::phys_word(" + set_gen + "));";
    } else if (tn == "virt_memory") {
      store = "sqlos::virt_store(addr_, sqlos::mem_byte(" + set_gen + "));";
    } else {
      store = img + "[sqlos::mem_idx(addr_)] = sqlos::mem_byte(" + set_gen +
              ");";
    }

    std::string code;
    code += "{\n";
    code += "  sqlos::Value va_ = " + addr_expr + ";\n";
    code += "  if (!va_.is_null()) {\n";
    code += "    sqlos::i64 addr_ = " + addr_fn + "(va_);\n";
    code += "    sqlos::Value v_addr = sqlos::Value::i(addr_);\n";
    code += "    sqlos::Value v_value = " + load + ";\n";
    code += "    (void)v_addr; (void)v_value;\n";  // may be unread
    const std::string cond = cond_code(c.rest, sc);
    if (!cond.empty()) code += "    if (" + cond + ") {\n";
    code += "    " + store + "\n";
    if (!cond.empty()) code += "    }\n";
    code += "  }\n";
    code += "}\n";
    return code;
  }

  const TableCG* cg = cg_for(s.table);
  if (cg == nullptr) internal("no storage for " + q(s.table));
  if (s.assignments.empty()) internal("UPDATE without assignments");

  Scope sc;
  const std::string loop = "i" + std::to_string(next_id()) + "_";
  const auto add_scan = [&](const TableCG& from, const std::string& key,
                            const std::string& var) {
    Binding b;
    b.key = key;
    for (const ColInfo& col : from.columns) {
      b.cols.push_back({col.name, ColSrc{true, from.storage, col.idx, "", var}});
    }
    sc.bindings.push_back(std::move(b));
    return "for (sqlos::u32 " + var + " = 0; " + var + " < " + from.storage +
           ".count; ++" + var + ") {\n";
  };
  std::vector<std::string> loops = {add_scan(*cg, rel_key, loop)};
  std::string from_storage;
  std::string from_loop;
  if (!s.from.empty()) {
    // UPDATE t SET ... FROM u WHERE ...: each row of t takes its values from
    // the first row of u that matches.
    const sql::TableRef& r = s.from[0];
    if (s.from.size() > 1 || r.kind != sql::TableRef::Kind::Table) {
      refuse("UPDATE ... FROM with anything but one table");
    }
    const Table* ft = catalog_.find(r.name);
    if (ft == nullptr) internal("table " + q(r.name) + " not in catalog");
    if (ft->kind == TableKind::View) refuse("SELECT from view " + q(ft->name));
    const TableCG* from = cg_for(r.name);
    if (from == nullptr) refuse("UPDATE ... FROM a hardware table");
    if (from->storage == cg->storage) refuse("UPDATE ... FROM the same table");
    if (!r.column_aliases.empty()) refuse("column aliases in UPDATE ... FROM");
    from_storage = from->storage;
    from_loop = "i" + std::to_string(next_id()) + "_";
    loops.push_back(add_scan(
        *from, lower(r.alias.empty() ? r.name : r.alias), from_loop));
  }

  std::string pre;
  const Scoped<std::string*> hoist(&hoist_, &pre);
  std::vector<std::vector<const sql::Expr*>> conditions(loops.size());
  if (s.where) {
    std::vector<const sql::Expr*> all;
    collect_conjuncts(s.where.get(), &all);
    for (const sql::Expr* e : all) {
      conditions[static_cast<std::size_t>(std::max(last_binding(*e, sc), 0))]
          .push_back(e);
    }
  }
  std::string code;
  std::string closers;
  for (std::size_t i = 0; i < loops.size(); ++i) {
    if (i > 0) {
      index_join(conditions[i], sc, from_storage, from_loop, &pre, &loops[i]);
    }
    code += loops[i];
    closers += "}\n";
    const std::string cond = cond_code(conditions[i], sc);
    if (!cond.empty()) {
      code += "if (" + cond + ") {\n";
      closers += "}\n";
    }
  }

  // Assignments are simultaneous: evaluate every right-hand side first.
  std::vector<int> fields;
  std::vector<std::string> temps;
  std::vector<bool> not_nulls;
  for (std::size_t i = 0; i < s.assignments.size(); ++i) {
    const auto& asg = s.assignments[i];
    if (!asg.second) internal("UPDATE assignment without an expression");
    if (asg.second->kind == K::Default) refuse("DEFAULT");
    const ColInfo* col = nullptr;
    for (const ColInfo& c : cg->columns) {
      if (c.name == lower(asg.first)) {
        col = &c;
        break;
      }
    }
    if (col == nullptr) internal("unknown column " + q(asg.first));
    const std::string tmp = "u" + std::to_string(i) + "_";
    code += "  sqlos::Value " + tmp + " = " + gen_expr(*asg.second, sc) + ";\n";
    fields.push_back(col->idx);
    temps.push_back(tmp);
    not_nulls.push_back(col->not_null);
  }
  for (std::size_t k = 0; k < temps.size(); ++k) {
    if (not_nulls[k]) {
      code += "  if (" + temps[k] + ".is_null()) sqlos::trap();\n";
    }
    code += "  " + cg->storage + ".c" + std::to_string(fields[k]) + "[" + loop +
            "] = " +
            (in_trigger_ ? "sqlos::keep(" + temps[k] + ")" : temps[k]) + ";\n";
  }
  if (loops.size() > 1) code += "break;\n";
  return pre + code + closers;
}

// ------------------------------------------------------------ DELETE --------

std::string Generator::gen_delete(const sql::DeleteStatement& s) {
  if (!s.with.empty()) refuse("WITH clause on DELETE");
  if (!s.returning.empty()) refuse("RETURNING");

  const Table* t = catalog_.find(s.table);
  if (t == nullptr) internal("unknown table " + q(s.table));
  if (t->kind == TableKind::View) internal("DELETE from view " + q(s.table));
  if (t->system()) internal(q(t->name) + " does not support DELETE");

  const TableCG* cg = cg_for(s.table);
  if (cg == nullptr) internal("no storage for " + q(s.table));
  const std::string rel_key = lower(s.alias.empty() ? s.table : s.alias);

  if (!s.where) return cg->storage + ".count = 0;\n";

  Scope sc;
  Binding b;
  b.key = rel_key;
  const std::string loop = "i" + std::to_string(next_id()) + "_";
  for (const ColInfo& col : cg->columns) {
    b.cols.push_back({col.name, ColSrc{true, cg->storage, col.idx, "", loop}});
  }
  sc.bindings.push_back(b);
  std::string code;
  const Scoped<std::string*> hoist(&hoist_, &code);
  const std::string cond = cond_code({s.where.get()}, sc);

  // Stable compaction: keep=0 counts the surviving prefix.
  code += "sqlos::u32 keep_ = 0;\n";
  code += "for (sqlos::u32 " + loop + " = 0; " + loop + " < " + cg->storage +
          ".count; ++" + loop + ") {\n";
  code += "  if (" + cond + ") continue;\n";
  code += "  if (" + loop + " != keep_) {\n";
  for (const ColInfo& col : cg->columns) {
    const std::string f = cg->storage + ".c" + std::to_string(col.idx);
    code += "    " + f + "[keep_] = " + f + "[" + loop + "];\n";
  }
  code += "  }\n";
  code += "  ++keep_;\n";
  code += "}\n";
  code += cg->storage + ".count = keep_;\n";
  return code;
}

// -------------------------------------------------------- expressions --------

std::string Generator::resolve_column(const sql::Expr& e, const Scope& sc) {
  if (e.parts.empty()) internal("column reference without a name");
  if (aggregate_ != nullptr && binding_of(e, sc) >= 0) {
    refuse("column " + q(join_dot(e.parts)) +
           " next to an aggregate function (GROUP BY)");
  }
  const std::string name = lower(e.parts.back());
  if (e.parts.size() >= 2) {
    const std::string qual = lower(e.parts[e.parts.size() - 2]);
    for (const Binding& b : sc.bindings) {
      if (b.key != qual) continue;
      for (const auto& col : b.cols) {
        if (col.first == name) return col_code(col.second);
      }
      internal("column " + join_dot(e.parts) + " does not exist in " + q(qual));
    }
    if (in_trigger_ && qual == "new") {
      const TableCG* row = cg_for("interrupt");
      for (const ColInfo& c : row->columns) {
        if (c.name == name) {
          return row->storage + ".c" + std::to_string(c.idx) + "[0]";
        }
      }
    }
    internal("unknown qualifier " + q(qual) + " in " + join_dot(e.parts));
  }
  const ColSrc* found = nullptr;
  int matches = 0;
  for (const Binding& b : sc.bindings) {
    for (const auto& col : b.cols) {
      if (col.first != name) continue;
      found = &col.second;
      ++matches;
    }
  }
  if (matches == 0) internal("column " + name + " did not resolve");
  if (matches > 1) internal("column " + name + " is ambiguous");
  return col_code(*found);
}

std::string Generator::gen_binary(const sql::Expr& e, const Scope& sc) {
  if (e.args.size() < 2 || !e.args[0] || !e.args[1]) {
    internal("binary operator without operands");
  }
  const std::string op = e.name;
  const std::string a = gen_expr(*e.args[0], sc);
  const std::string b = gen_expr(*e.args[1], sc);
  std::string fn;
  if (op == "=") {
    fn = "v_eq";
  } else if (op == "<>" || op == "!=") {
    fn = "v_neq";
  } else if (op == "<") {
    fn = "v_lt";
  } else if (op == "<=") {
    fn = "v_le";
  } else if (op == ">") {
    fn = "v_gt";
  } else if (op == ">=") {
    fn = "v_ge";
  } else if (upper(op) == "AND") {
    fn = "v_and";
  } else if (upper(op) == "OR") {
    fn = "v_or";
  } else if (op == "||") {
    fn = "v_cat";
  } else if (op == "+") {
    fn = "v_add";
  } else if (op == "-") {
    fn = "v_sub";
  } else if (op == "*") {
    fn = "v_mul";
  } else if (op == "/") {
    fn = "v_div";
  } else if (op == "%") {
    fn = "v_mod";
  } else if (op == "^") {
    fn = "v_pow";
  } else if (op == "&") {
    fn = "v_band";
  } else if (op == "|") {
    fn = "v_bor";
  } else if (op == "<<") {
    fn = "v_shl";
  } else if (op == ">>") {
    fn = "v_shr";
  } else {
    refuse("operator " + q(e.name));
  }
  return "sqlos::" + fn + "(" + a + ", " + b + ")";
}

std::string Generator::gen_case(const sql::Expr& e, const Scope& sc) {
  if (e.args.size() != e.results.size()) internal("CASE branch mismatch");
  // Only the branch taken is evaluated, its subqueries included.
  const Scoped<std::string*> in_place(&hoist_, nullptr);
  std::string chain =
      e.else_result ? gen_expr(*e.else_result, sc) : "sqlos::Value::null()";

  if (e.operand) {
    // Simple CASE: evaluate the subject exactly once.
    const int id = next_id();
    const std::string op = "cs" + std::to_string(id) + "_";
    for (int i = static_cast<int>(e.args.size()) - 1; i >= 0; --i) {
      const std::size_t k = static_cast<std::size_t>(i);
      const std::string w = gen_expr(*e.args[k], sc);
      const std::string r = gen_expr(*e.results[k], sc);
      chain = "((sqlos::truth(sqlos::v_eq(" + op + ", " + w + "))) ? (" + r +
              ") : (" + chain + "))";
    }
    return "[&]() { sqlos::Value " + op + " = " + gen_expr(*e.operand, sc) +
           "; return " + chain + "; }()";
  }
  for (int i = static_cast<int>(e.args.size()) - 1; i >= 0; --i) {
    const std::size_t k = static_cast<std::size_t>(i);
    const std::string w = gen_expr(*e.args[k], sc);
    const std::string r = gen_expr(*e.results[k], sc);
    chain = "((sqlos::truth(" + w + ")) ? (" + r + ") : (" + chain + "))";
  }
  return chain;
}

std::string Generator::gen_aggregate(const sql::Expr& e, const Scope& sc) {
  const std::string fn = lower(e.parts.back());
  if (aggregate_ == nullptr) {
    refuse("aggregate function " + q(fn) + " outside a select list");
  }
  if (e.distinct) refuse("DISTINCT in an aggregate function");
  AggregateContext* const context = aggregate_;
  std::string var = "agg" + std::to_string(next_id()) + "_";
  if (context->group.empty()) {
    context->declare += "sqlos::Agg " + var + ";\n";
  } else {
    context->declare +=
        "static sqlos::Agg " + var + "[SQLOS_TABLE_CAP];\n";
    var += "[" + context->group + "]";
    context->accumulate += "if (fresh_) " + var + " = sqlos::Agg();\n";
  }
  if (e.star) {
    context->accumulate += "sqlos::agg_count_row(" + var + ");\n";
    return "sqlos::agg_count_result(" + var + ")";
  }
  if (e.args.size() != 1 || !e.args[0]) {
    refuse("aggregate function " + q(fn) + " without exactly one argument");
  }
  // The argument is a row's: columns are fine there, aggregates are not.
  const Scoped<AggregateContext*> row(&aggregate_, nullptr);
  const Scoped<NumberContext*> no_number(&number_, nullptr);
  const std::string arg = gen_expr(*e.args[0], sc);
  const std::string add = fn == "avg" ? "sum" : fn;
  context->accumulate +=
      "sqlos::agg_" + add + "(" + var + ", " + arg + ");\n";
  if (fn == "count") return "sqlos::agg_count_result(" + var + ")";
  if (fn == "avg") return "sqlos::agg_avg_result(" + var + ")";
  return "sqlos::agg_result(" + var + ")";
}

std::string Generator::gen_call(const sql::Expr& e, const Scope& sc) {
  if (e.parts.empty()) internal("unnamed function call");
  const std::string fn = lower(e.parts.back());
  if (fn == "row_number" && e.over != nullptr && e.over->order_by.empty() &&
      e.over->partition_by.empty() && e.over->frame_type.empty()) {
    if (number_ == nullptr) refuse("row_number() outside a select list");
    const std::string var = "rn" + std::to_string(next_id()) + "_";
    *number_->declare += "sqlos::i64 " + var + " = 0;\n";
    *number_->count += "++" + var + ";\n";
    return "sqlos::Value::i(" + var + ")";
  }
  if (e.over != nullptr) refuse("window function");
  if (is_aggregate_name(fn)) return gen_aggregate(e, sc);
  if (e.star) refuse("star in expression");

  std::vector<std::string> args;
  for (const sql::ExprPtr& a : e.args) {
    if (a) args.push_back(gen_expr(*a, sc));
  }
  auto arity = [&](std::size_t want) {
    if (args.size() != want) {
      internal("function " + q(fn) + " with " + std::to_string(args.size()) +
               " argument(s)");
    }
  };

  if (fn == "length") {
    arity(1);
    return "sqlos::fn_length(" + args[0] + ")";
  }
  if (fn == "lower") {
    arity(1);
    return "sqlos::fn_lower(" + args[0] + ")";
  }
  if (fn == "upper") {
    arity(1);
    return "sqlos::fn_upper(" + args[0] + ")";
  }
  if (fn == "substr" || fn == "substring") {
    if (args.size() == 2) return "sqlos::fn_substr(" + args[0] + ", " + args[1] + ")";
    if (args.size() == 3) {
      return "sqlos::fn_substr(" + args[0] + ", " + args[1] + ", " + args[2] +
             ")";
    }
    internal("function " + q(fn) + " with " + std::to_string(args.size()) +
             " argument(s)");
  }
  if (fn == "trim") {
    arity(1);
    return "sqlos::fn_trim(" + args[0] + ")";
  }
  if (fn == "ltrim") {
    arity(1);
    return "sqlos::fn_ltrim(" + args[0] + ")";
  }
  if (fn == "rtrim") {
    arity(1);
    return "sqlos::fn_rtrim(" + args[0] + ")";
  }
  if (fn == "replace") {
    arity(3);
    return "sqlos::fn_replace(" + args[0] + ", " + args[1] + ", " + args[2] +
           ")";
  }
  if (fn == "round") {
    if (args.size() == 1) return "sqlos::fn_round(" + args[0] + ")";
    if (args.size() == 2) {
      return "sqlos::fn_round(" + args[0] + ", " + args[1] + ")";
    }
    internal("function " + q(fn) + " with " + std::to_string(args.size()) +
             " argument(s)");
  }
  if (fn == "floor") {
    arity(1);
    return "sqlos::fn_floor(" + args[0] + ")";
  }
  if (fn == "ceil" || fn == "ceiling") {
    arity(1);
    return "sqlos::fn_ceil(" + args[0] + ")";
  }
  if (fn == "abs") {
    arity(1);
    return "sqlos::fn_abs(" + args[0] + ")";
  }
  if (fn == "nullif") {
    arity(2);
    return "sqlos::fn_nullif(" + args[0] + ", " + args[1] + ")";
  }
  if (fn == "hex") {
    arity(1);
    return "sqlos::fn_hex(" + args[0] + ")";
  }
  if (fn == "coalesce") {
    if (args.size() < 2) {
      internal("function 'coalesce' with " + std::to_string(args.size()) +
               " argument(s)");
    }
    std::string code = args.back();
    for (int i = static_cast<int>(args.size()) - 2; i >= 0; --i) {
      code = "sqlos::v_coalesce2(" + args[static_cast<std::size_t>(i)] + ", " +
             code + ")";
    }
    return code;
  }
  refuse("function " + q(join_dot(e.parts)));
}

std::string Generator::gen_scalar_subquery(const sql::Expr& e,
                                           const Scope& sc) {
  if (e.subquery == nullptr) internal("subquery expression without a query");
  // Scalar subquery, evaluated inline. The scope mirrors the validator's
  // subquery_scope: the statement's CTEs, not the enclosing FROM
  // relations — so this is uncorrelated (correlation is caught as an
  // unknown column before codegen). Empty result is NULL; a second row
  // is the standard SQL error, taken through trap() like every other
  // runtime violation.
  Scope inner;
  inner.ctes = sc.ctes;
  const std::string tag = std::to_string(next_id());
  const std::string cap = "cap" + tag + "_";
  const std::string out = "out" + tag + "_";
  const std::string seen = "seen" + tag + "_";
  const std::string ctx = "capctx" + tag + "_";
  std::vector<std::string> names;
  const std::string core =
      gen_select_core(*e.subquery, inner, cap, nullptr, &names);
  if (names.size() != 1) {
    internal("scalar subquery produces " + std::to_string(names.size()) +
             " columns");
  }
  std::string code = "([&]() -> sqlos::Value {\n";
  code += "  sqlos::Value " + out + " = sqlos::Value::null();\n";
  code += "  bool " + seen + " = false;\n";
  code += "  struct CapCtx" + tag + "_ {\n";
  code += "    sqlos::Value* out;\n";
  code += "    bool* seen;\n";
  code += "  };\n";
  code += "  CapCtx" + tag + "_ " + ctx + " = {&" + out + ", &" + seen +
          "};\n";
  code += "  sqlos::Sink " + cap + ";\n";
  code += "  " + cap + ".fn = [](void* c_, const sqlos::Row* r_) {\n";
  code += "    CapCtx" + tag + "_* cap_ = static_cast<CapCtx" + tag +
          "_*>(c_);\n";
  code += "    if (*cap_->seen) sqlos::trap();\n";
  code += "    *cap_->seen = true;\n";
  code += "    *cap_->out = r_->count > 0u ? r_->cells[0] : "
          "sqlos::Value::null();\n";
  code += "  };\n";
  code += "  " + cap + ".hdr = nullptr;\n";
  code += "  " + cap + ".ctx = &" + ctx + ";\n";
  code += core;
  code += "  return " + out + ";\n";
  code += "}())";
  return code;
}

std::string Generator::gen_expr(const sql::Expr& e, const Scope& sc) {
  if (aggregate_ != nullptr) {
    for (const auto& key : aggregate_->keys) {
      if (same_expr(e, *key.first, sc)) return key.second;
    }
  }
  switch (e.kind) {
    case K::Literal: {
      if (std::holds_alternative<std::nullptr_t>(e.literal)) {
        return "sqlos::Value::null()";
      }
      if (const auto* n = std::get_if<long long>(&e.literal)) {
        return "sqlos::Value::i(" + std::to_string(*n) + "LL)";
      }
      if (const auto* d = std::get_if<double>(&e.literal)) {
        return "sqlos::Value::r(" + fmt_double(*d) + ")";
      }
      if (const auto* t = std::get_if<std::string>(&e.literal)) {
        return "sqlos::Value::t(" + c_string(*t) + ", " +
               std::to_string(t->size()) + ")";
      }
      if (const auto* b = std::get_if<bool>(&e.literal)) {
        return "sqlos::Value::b(" + bool_lit(*b) + ")";
      }
      internal("unknown literal");
    }
    case K::Parameter:
      refuse("bind parameter");
    case K::ColumnRef:
      return resolve_column(e, sc);
    case K::Star:
      refuse("star in expression");
    case K::Unary: {
      if (e.args.empty() || !e.args[0]) internal("unary without an operand");
      const std::string a = gen_expr(*e.args[0], sc);
      if (e.name == "NOT") return "sqlos::v_not(" + a + ")";
      if (e.name == "-") return "sqlos::v_neg(" + a + ")";
      if (e.name == "+") return "(" + a + ")";
      if (e.name == "~") return "sqlos::v_bitnot(" + a + ")";
      refuse("unary operator " + q(e.name));
    }
    case K::Binary:
      return gen_binary(e, sc);
    case K::NullTest: {
      if (e.args.empty() || !e.args[0]) internal("IS NULL without an operand");
      const std::string a = gen_expr(*e.args[0], sc);
      std::string test = "sqlos::v_is_null(" + a + ")";
      if (e.negated) test = "!(" + test + ")";
      return "sqlos::Value::b(" + test + ")";
    }
    case K::BoolTest: {
      if (e.args.empty() || !e.args[0]) internal("IS test without an operand");
      const std::string a = gen_expr(*e.args[0], sc);
      const std::string kw = upper(e.name);
      std::string test;
      if (kw == "TRUE") {
        test = "sqlos::v_is_true(" + a + ")";
      } else if (kw == "FALSE") {
        test = "sqlos::v_is_false(" + a + ")";
      } else if (kw == "UNKNOWN") {
        test = "sqlos::v_is_null(" + a + ")";
      } else {
        internal("unknown IS test " + q(e.name));
      }
      if (e.negated) test = "!(" + test + ")";
      return "sqlos::Value::b(" + test + ")";
    }
    case K::In: {
      if (e.subquery != nullptr) refuse("IN (subquery)");
      if (e.args.empty() || !e.args[0]) internal("IN without an operand");
      const std::string x = gen_expr(*e.args[0], sc);
      std::vector<std::string> items;
      for (std::size_t i = 1; i < e.args.size(); ++i) {
        const sql::Expr& m = *e.args[i];
        if (m.kind == K::Subquery || m.subquery) refuse("IN (subquery)");
        items.push_back(gen_expr(m, sc));
      }
      if (items.empty()) internal("IN without choices");
      const std::string arr = "vs" + std::to_string(next_id()) + "_";
      std::string code = "[&]() { const sqlos::Value " + arr + "[] = {";
      for (std::size_t i = 0; i < items.size(); ++i) {
        if (i != 0) code += ", ";
        code += items[i];
      }
      code += "}; return sqlos::v_in(" + x + ", " + arr + ", " +
              std::to_string(items.size()) + "); }()";
      if (e.negated) code = "sqlos::v_not(" + code + ")";
      return code;
    }
    case K::Like: {
      if (e.args.size() < 2 || !e.args[0] || !e.args[1]) {
        internal("LIKE without operands");
      }
      const std::string kw = upper(e.name);
      if (kw == "GLOB") refuse("GLOB");
      if (kw != "LIKE" && kw != "ILIKE") refuse("operator " + q(e.name));
      const bool icase = kw == "ILIKE";
      const std::string s0 = gen_expr(*e.args[0], sc);
      const std::string p0 = gen_expr(*e.args[1], sc);
      std::string code;
      if (e.args.size() > 2 && e.args[2]) {
        code = "sqlos::v_like_esc(" + s0 + ", " + p0 + ", " +
               gen_expr(*e.args[2], sc) + ", " + bool_lit(icase) + ")";
      } else {
        code = "sqlos::v_like(" + s0 + ", " + p0 + ", " + bool_lit(icase) + ")";
      }
      if (e.negated) code = "sqlos::v_not(" + code + ")";
      return code;
    }
    case K::Between: {
      if (e.args.size() < 3 || !e.args[0] || !e.args[1] || !e.args[2]) {
        internal("BETWEEN without bounds");
      }
      // Evaluate the operand exactly once.
      const std::string t = "bt" + std::to_string(next_id()) + "_";
      std::string code = "[&]() { sqlos::Value " + t + " = " +
                         gen_expr(*e.args[0], sc) + "; return sqlos::v_and(" +
                         "sqlos::v_ge(" + t + ", " + gen_expr(*e.args[1], sc) +
                         "), sqlos::v_le(" + t + ", " +
                         gen_expr(*e.args[2], sc) + ")); }()";
      if (e.negated) code = "sqlos::v_not(" + code + ")";
      return code;
    }
    case K::Exists:
      refuse("EXISTS");
    case K::Subquery: {
      if (hoist_ == nullptr || e.subquery == nullptr ||
          reads_hardware(*e.subquery)) {
        return gen_scalar_subquery(e, sc);
      }
      const std::string code = gen_scalar_subquery(e, sc);
      const std::string var = "once" + std::to_string(next_id()) + "_";
      *hoist_ += "const sqlos::Value " + var + " = " + code + ";\n";
      return var;
    }
    case K::FunctionCall:
      return gen_call(e, sc);
    case K::Cast: {
      if (e.args.empty() || !e.args[0]) internal("CAST without an operand");
      const std::string a = gen_expr(*e.args[0], sc);
      Type t = Type::Unknown;
      if (!type_from_name(e.type_name, &t)) {
        refuse("CAST to unknown type " + q(e.type_name));
      }
      switch (t) {
        case Type::Int:
          return "sqlos::v_cast(" + a + ", sqlos::CType::Int)";
        case Type::Real:
          return "sqlos::v_cast(" + a + ", sqlos::CType::Real)";
        case Type::Text:
          return "sqlos::v_cast(" + a + ", sqlos::CType::Text)";
        case Type::Bool:
          return "sqlos::v_cast(" + a + ", sqlos::CType::Bool)";
        default:
          refuse("CAST to " + type_name(t));
      }
    }
    case K::Collate:
      refuse("COLLATE");
    case K::Case:
      return gen_case(e, sc);
    case K::Row:
      refuse("row constructor");
    case K::Subscript:
      refuse("subscript");
    case K::Quantified:
      refuse("quantified comparison");
    case K::Default:
      refuse("DEFAULT");
  }
  internal("unknown expression kind");
}

// ------------------------------------------------------------ assembly -------

std::string Generator::assemble() const {
  std::string out;
  out += "// Generated by sqlos --emit. Do not edit.\n";
  out += "// SQL-OS: SQL compiled ahead of time to C++; nothing interprets it.\n\n";
  out += "#include \"sqlos/runtime/sqlos_runtime.hpp\"\n\n";
  out += "namespace {\n\n";
  for (const auto& entry : storage_) {
    const TableCG& cg = entry.second;
    if (cg.view || cg.runtime) continue;
    out += emit_struct(cg.storage, cg.field_count);
  }
  for (const auto& wl : worklists_) {
    out += emit_struct(wl.first, wl.second);
  }
  out += "\n";
  for (std::size_t i = 0; i < bodies_.size(); ++i) {
    out += "static void s" + std::to_string(i) + "(sqlos::Sink sink) {\n";
    out += "  (void)sink;\n";
    out += bodies_[i];
    out += "}\n\n";
  }
  for (std::size_t i = 0; i < triggers_.size(); ++i) {
    for (std::size_t k = 0; k < triggers_[i].steps.size(); ++k) {
      out += "static void t" + std::to_string(i) + "_" + std::to_string(k) +
             "(sqlos::Sink sink) {\n";
      out += "  (void)sink;\n";
      out += triggers_[i].steps[k];
      out += "}\n\n";
    }
  }
  // Everything that can hold on to text between interrupts is a table, so the
  // tables are all the roots there are.
  out += "[[maybe_unused]] static void collect_text() {\n";
  out += "  sqlos::gc_begin();\n";
  for (const auto& entry : storage_) {
    const TableCG& cg = entry.second;
    if (cg.view || cg.runtime) continue;
    out += "  for (sqlos::u32 i = 0; i < " + cg.storage + ".count; ++i) {\n";
    for (int k = 0; k < cg.field_count; ++k) {
      out += "    sqlos::gc_move(" + cg.storage + ".c" + std::to_string(k) +
             "[i]);\n";
    }
    out += "  }\n";
  }
  out += "}\n\n";
  out += "}  // namespace\n\n";
  out += "extern \"C\" void sqlos_interrupt(sqlos::i64 vector, sqlos::i64 "
         "error, sqlos::i64 address, sqlos::SinkFn emit, sqlos::HeaderFn "
         "header, void* user) {\n";
  out += "  sqlos::Sink sink;\n";
  out += "  sink.fn = emit;\n";
  out += "  sink.hdr = header;\n";
  out += "  sink.ctx = user;\n";
  out += "  (void)sink;\n";
  out += "  sqlos::interrupt_begin(vector, error, address);\n";
  for (std::size_t i = 0; i < triggers_.size(); ++i) {
    const Trigger& t = triggers_[i];
    out += t.when.empty() ? "  {\n" : "  if (" + t.when + ") {\n";
    for (std::size_t k = 0; k < t.steps.size(); ++k) {
      out += "    t" + std::to_string(i) + "_" + std::to_string(k) +
             "(sink);\n";
    }
    out += "  }\n";
  }
  out += "  sqlos::interrupt_end();\n";
  out += "  if (sqlos::gc_wanted()) collect_text();\n";
  out += "}\n\n";
  out += "extern \"C\" void sqlos_program(sqlos::SinkFn emit, "
         "sqlos::HeaderFn header, void* user) {\n";
  out += "  sqlos::arena_reset();\n";
  out += "  sqlos::Sink sink;\n";
  out += "  sink.fn = emit;\n";
  out += "  sink.hdr = header;\n";
  out += "  sink.ctx = user;\n";
  if (bodies_.empty()) out += "  (void)sink;\n";
  for (std::size_t i = 0; i < bodies_.size(); ++i) {
    out += "  s" + std::to_string(i) + "(sink);\n";
  }
  out += "}\n";
  return out;
}

}  // namespace

CodegenResult generate(const std::vector<sql::Statement>& statements,
                       const std::vector<SourcePos>& positions) {
  Generator gen(positions);
  return gen.run(statements);
}

}  // namespace sqlos
