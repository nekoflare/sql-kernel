#include "sqlos/catalog.hpp"

#include <cctype>

namespace sqlos {
namespace {

std::string lower(std::string_view word) {
  std::string out;
  out.reserve(word.size());
  for (char c : word) {
    out.push_back(
        static_cast<char>(std::tolower(static_cast<unsigned char>(c))));
  }
  return out;
}

void trim(std::string* s) {
  while (!s->empty() && s->back() == ' ') s->pop_back();
  std::size_t start = 0;
  while (start < s->size() && (*s)[start] == ' ') ++start;
  if (start > 0) *s = s->substr(start);
}

bool in_set(const std::string& word, const char* const* set, std::size_t n) {
  for (std::size_t i = 0; i < n; ++i) {
    if (word == set[i]) return true;
  }
  return false;
}

Table make_io_table(int width, bool read) {
  const std::string w = std::to_string(width);
  Table table;
  table.name = "io_" + w + (read ? "_read" : "_write");
  table.sys = read ? SystemClass::IoRead : SystemClass::IoWrite;
  table.io_width = width;
  table.columns.push_back({"port", Type::Int});
  table.columns.push_back({"value", Type::Int});
  // `wait` is the read's budget, not a property of the byte: how many
  // milliseconds the scan re-reads its port while the rest of the WHERE
  // does not hold yet. Reads only — writes take effect when they happen.
  if (read) table.columns.push_back({"wait", Type::Int});
  return table;
}

Table make_memory_table(const std::string& name) {
  Table table;
  table.name = name;
  table.sys = SystemClass::Memory;
  table.columns.push_back({"address", Type::Int});
  table.columns.push_back({"value", Type::Int});
  return table;
}

// The qword window onto physical RAM: `address` is an 8-aligned byte
// address, `value` is the little-endian 64-bit word stored there. The
// page tables this table exposes live in the frames the SQL allocator
// hands out, so SQL can read and write entries without any C++ knowing
// what a page table is.
Table make_phys_table() {
  Table table;
  table.name = "phys";
  table.sys = SystemClass::Phys;
  table.columns.push_back({"address", Type::Int});
  table.columns.push_back({"value", Type::Int});
  return table;
}

// The data path *through* a mapping: `address` is a virtual address and
// the hardware page tables translate it. Byte-addressable, same shape as
// `memory`, but the backing is whatever the page tables say.
Table make_virt_memory_table() { return make_memory_table("virt_memory"); }

// Load the page-table root: INSERT only, one value column, the CR3
// physical address (4096-aligned).
Table make_cr3_write_table() {
  Table table;
  table.name = "cr3_write";
  table.sys = SystemClass::Cr3Write;
  table.columns.push_back({"value", Type::Int});
  return table;
}

// The interrupted context, always one row: whatever the CPU was running when
// the interrupt arrived. What the row holds when the triggers are done is
// what the CPU goes on with, so a context switch is an UPDATE of it. Column
// order mirrors CpuStore in the runtime.
Table make_cpu_table() {
  Table table;
  table.name = "cpu";
  table.sys = SystemClass::Cpu;
  for (const char* reg :
       {"rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp",
        "r8", "r9", "r10", "r11", "r12", "r13", "r14",
        "r15", "rip", "cs", "rflags", "rsp", "ss", "cr3"}) {
    table.columns.push_back({reg, Type::Int});
  }
  return table;
}

// One row for each interrupt, exception or `int 0x80`, there only while its
// triggers run. Nothing but the hardware inserts into it.
Table make_interrupt_table() {
  Table table;
  table.name = "interrupt";
  table.sys = SystemClass::Interrupt;
  table.columns.push_back({"vector", Type::Int});
  table.columns.push_back({"error", Type::Int});    // error code, or 0
  table.columns.push_back({"address", Type::Int});  // CR2: page faults
  return table;
}

// The boot environment as SQL sees it: one row per Limine memory-map
// entry. Address columns are TEXT hex — upper-half HHDM/kernel addresses
// do not fit SQL's signed integers — while lengths stay INT so they
// compute.
Table make_memory_map_table() {
  Table table;
  table.name = "memory_map";
  table.sys = SystemClass::Boot;
  table.columns.push_back({"base", Type::Int});
  table.columns.push_back({"length", Type::Int});
  table.columns.push_back({"type", Type::Text});
  return table;
}

// Facts about this boot in a single row; a column whose response was
// absent arrives as NULL.
Table make_boot_info_table() {
  Table table;
  table.name = "boot_info";
  table.sys = SystemClass::Boot;
  table.columns.push_back({"hhdm_offset", Type::Text});
  table.columns.push_back({"kernel_phys_base", Type::Text});
  table.columns.push_back({"kernel_virt_base", Type::Text});
  table.columns.push_back({"bootloader", Type::Text});
  table.columns.push_back({"bootloader_version", Type::Text});
  table.columns.push_back({"cmdline", Type::Text});
  table.columns.push_back({"firmware", Type::Text});
  table.columns.push_back({"framebuffer_addr", Type::Text});
  table.columns.push_back({"framebuffer_width", Type::Int});
  table.columns.push_back({"framebuffer_height", Type::Int});
  table.columns.push_back({"framebuffer_bpp", Type::Int});
  table.columns.push_back({"module_count", Type::Int});
  table.columns.push_back({"boot_time", Type::Int});
  table.columns.push_back({"cr3", Type::Int});  // page-table root, physical
  return table;
}

}  // namespace

// --- types -----------------------------------------------------------------

std::string type_name(Type type) {
  switch (type) {
    case Type::Unknown:
      return "UNKNOWN";
    case Type::Null:
      return "NULL";
    case Type::Int:
      return "INT";
    case Type::Real:
      return "REAL";
    case Type::Text:
      return "TEXT";
    case Type::Bool:
      return "BOOL";
  }
  return "UNKNOWN";
}

bool assignable(Type value, Type column) {
  if (value == Type::Unknown || value == Type::Null) return true;
  if (column == Type::Unknown || column == Type::Null) return true;
  if (value == column) return true;
  // Widening inside the numeric family only.
  return value == Type::Int && column == Type::Real;
}

bool comparable(Type left, Type right) {
  if (left == Type::Unknown || left == Type::Null) return true;
  if (right == Type::Unknown || right == Type::Null) return true;
  if (left == right) return true;
  return (left == Type::Int || left == Type::Real) &&
         (right == Type::Int || right == Type::Real);
}

bool unify_types(Type left, Type right, Type* out) {
  if (left == Type::Unknown || left == Type::Null) {
    *out = right;
    return true;
  }
  if (right == Type::Unknown || right == Type::Null) {
    *out = left;
    return true;
  }
  if (left == right) {
    *out = left;
    return true;
  }
  if ((left == Type::Int || left == Type::Real) &&
      (right == Type::Int || right == Type::Real)) {
    *out = Type::Real;
    return true;
  }
  return false;
}

bool type_from_name(std::string_view raw, Type* out) {
  std::string base = lower(raw);
  const std::size_t paren = base.find('(');
  if (paren != std::string::npos) base = base.substr(0, paren);
  trim(&base);
  if (base.empty()) {  // untyped column
    *out = Type::Unknown;
    return true;
  }

  static const char* kInt[] = {"int",     "integer", "tinyint",  "smallint",
                               "mediumint", "bigint", "int1",     "int2",
                               "int4",    "int8",    "serial",   "bigserial"};
  static const char* kReal[] = {"real",   "float",  "double", "numeric",
                                "decimal"};
  static const char* kText[] = {"text",     "varchar", "char",  "nchar",
                                "nvarchar", "blob",    "uuid",  "clob",
                                "character varying"};
  static const char* kBool[] = {"bool", "boolean"};

  if (in_set(base, kInt, sizeof(kInt) / sizeof(*kInt))) {
    *out = Type::Int;
    return true;
  }
  if (in_set(base, kReal, sizeof(kReal) / sizeof(*kReal))) {
    *out = Type::Real;
    return true;
  }
  if (in_set(base, kText, sizeof(kText) / sizeof(*kText))) {
    *out = Type::Text;
    return true;
  }
  if (in_set(base, kBool, sizeof(kBool) / sizeof(*kBool))) {
    *out = Type::Bool;
    return true;
  }
  // Temporal types are stored as text (ISO-8601 strings sort lexically).
  if (base == "date" || base == "time" || base == "datetime" ||
      base == "timestamp" || base.rfind("timestamp ", 0) == 0 ||
      base.rfind("time ", 0) == 0) {
    *out = Type::Text;
    return true;
  }
  return false;
}

// --- catalog ---------------------------------------------------------------

std::string Catalog::key(std::string_view name) { return lower(name); }

Catalog::Catalog() {
  for (int width : {8, 16, 32}) {
    const Table read = make_io_table(width, /*read=*/true);
    const Table write = make_io_table(width, /*read=*/false);
    tables_.emplace(key(read.name), read);
    tables_.emplace(key(write.name), write);
  }
  const Table memory = make_memory_table("memory");
  const Table volatile_memory = make_memory_table("volatile_memory");
  const Table virt_memory = make_virt_memory_table();
  const Table phys = make_phys_table();
  const Table cr3_write = make_cr3_write_table();
  tables_.emplace(key(memory.name), memory);
  tables_.emplace(key(volatile_memory.name), volatile_memory);
  tables_.emplace(key(virt_memory.name), virt_memory);
  tables_.emplace(key(phys.name), phys);
  tables_.emplace(key(cr3_write.name), cr3_write);
  const Table memory_map = make_memory_map_table();
  const Table boot_info = make_boot_info_table();
  tables_.emplace(key(memory_map.name), memory_map);
  tables_.emplace(key(boot_info.name), boot_info);
  const Table cpu = make_cpu_table();
  const Table interrupt = make_interrupt_table();
  tables_.emplace(key(cpu.name), cpu);
  tables_.emplace(key(interrupt.name), interrupt);
}

const Table* Catalog::find(std::string_view name) const {
  const auto it = tables_.find(key(name));
  return it == tables_.end() ? nullptr : &it->second;
}

Table* Catalog::find_mut(std::string_view name) {
  const auto it = tables_.find(key(name));
  return it == tables_.end() ? nullptr : &it->second;
}

bool Catalog::insert(Table table, bool replace) {
  const std::string k = key(table.name);
  const auto it = tables_.find(k);
  if (it != tables_.end()) {
    if (!replace) return false;
    // Never allow user DDL to clobber a built-in, even with OR REPLACE.
    if (it->second.system()) return false;
  }
  if (indexes_.count(k) != 0 && !replace) return false;
  tables_[k] = std::move(table);
  return true;
}

bool Catalog::erase(std::string_view name) {
  return tables_.erase(key(name)) != 0;
}

bool Catalog::has_index(std::string_view name) const {
  return indexes_.count(key(name)) != 0;
}

bool Catalog::add_index(std::string_view name) {
  const std::string k = key(name);
  if (indexes_.count(k) != 0 || tables_.count(k) != 0) return false;
  indexes_.insert(k);
  return true;
}

bool Catalog::erase_index(std::string_view name) {
  return indexes_.erase(key(name)) != 0;
}

}  // namespace sqlos
