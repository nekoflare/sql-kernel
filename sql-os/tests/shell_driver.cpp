// Runs a kernel made of limine-e9/kernel/src/sql/ (the shell one) as an
// ordinary program: memory, the framebuffer in it, the keyboard controller
// and the CPU are pretended, everything else is the kernel's own SQL.
//
// Every line of stdin is typed, and what the shell prints for it goes to
// stdout. A trap kills this program with SIGILL, as it would the machine.
// Build with -DSQLOS_HOSTED -DSQLOS_PHYS_BYTES=0x1000000.

#include <cstdio>
#include <iostream>
#include <map>
#include <string>

#include "sqlos/runtime/sqlos_runtime.hpp"

extern "C" void sqlos_program(sqlos::SinkFn, sqlos::HeaderFn, void*);

namespace {

using sqlos::Value;

constexpr long long kRoot = 4096;             // the kernel's page tables
constexpr long long kProgram = 0x400000;      // where a process's code is

// print_out logs `SELECT line, x, text FROM out`: the lines are put together
// again from that. Other result sets (processes starting, dying) are not
// the shell's.
bool printing = false;
std::map<long long, std::string> lines;

void on_header(void*, const char* const* cols, sqlos::u32 count) {
  if (count == 0) {
    for (const auto& line : lines) std::cout << line.second << "\n";
    lines.clear();
    printing = false;
    return;
  }
  printing = std::string(cols[0]) == "line";
}

void on_row(void*, const sqlos::Row* row) {
  if (!printing) return;
  std::string& line = lines[row->cells[0].as_int];
  const std::size_t x = static_cast<std::size_t>(row->cells[1].as_int);
  if (line.size() < x) line.resize(x, ' ');
  line += std::string(row->cells[2].as_text.p, row->cells[2].as_text.len);
}

void interrupt(int vector) {
  sqlos_interrupt(vector, 0, 0, on_row, on_header, nullptr);
}

// The CPU goes on with whatever the cpu row says, which is a process if it
// has page tables of its own. SHELL is told by its code: mov $6, %eax.
bool in_shell() {
  const long long root = sqlos::g_cpu.c20[0].as_int;
  if (root == kRoot) return false;
  const long long kernel_root = sqlos::g_hosted_cr3;
  sqlos::g_hosted_cr3 = root;
  const bool shell = sqlos::virt_load(kProgram) == 0xb8 &&
                     sqlos::virt_load(kProgram + 1) == 6;
  sqlos::g_hosted_cr3 = kernel_root;
  return shell;
}

// Lets the machine run until the shell waits for a key again. Everything but
// the shell uses its time up.
bool settle() {
  int quiet = 0;
  for (int i = 0; i < 100000; ++i) {
    if (in_shell()) {
      sqlos::g_cpu.c0[0] = Value::i(6);
      interrupt(128);
      quiet = 0;
    } else {
      interrupt(32);
      if (++quiet > 60) return true;
    }
  }
  return false;
}

void key(int scancode) {
  sqlos::g_hosted_kb_head = 0;
  sqlos::g_hosted_kb_count = 1;
  sqlos::g_hosted_kb_keys[0] = static_cast<sqlos::u8>(scancode);
  interrupt(33);
}

void type(char c) {
  static const char* kPlain =
      "\0\0" "1234567890-=\0\0qwertyuiop[]\0\0asdfghjkl;'`\0\\zxcvbnm,./";
  static const char* kShifted =
      "\0\0" "!@#$%^&*()_+\0\0QWERTYUIOP{}\0\0ASDFGHJKL:\"~\0|ZXCVBNM<>?";
  if (c == ' ') return key(57);
  for (int code = 2; code < 54; ++code) {
    if (kPlain[code] == c) return key(code);
    if (kShifted[code] == c) {
      key(42);
      key(code);
      key(170);
      return;
    }
  }
}

void fill_boot_tables() {
  sqlos::MemoryMapStore& map = sqlos::g_memory_map;
  const struct { long long base, length; const char* type; } regions[] = {
      {0, 0x100000, "reserved"},
      {0x100000, 0x500000, "usable"},
      {0x800000, 1280 * 800 * 4, "framebuffer"}};
  for (const auto& r : regions) {
    map.c0[map.count] = Value::i(r.base);
    map.c1[map.count] = Value::i(r.length);
    map.c2[map.count] = Value::t(
        r.type, static_cast<sqlos::u32>(std::string(r.type).size()));
    ++map.count;
  }
  sqlos::BootInfoStore& info = sqlos::g_boot_info;
  info.count = 1;
  info.c3[0] = Value::t("Limine", 6);
  info.c4[0] = Value::t("test", 4);
  info.c6[0] = Value::t("x86bios", 7);
  info.c8[0] = Value::i(1280);
  info.c9[0] = Value::i(800);
  info.c10[0] = Value::i(32);
  info.c12[0] = Value::i(1767225600);
  info.c13[0] = Value::i(kRoot);
  sqlos::g_hosted_cr3 = kRoot;
}

}  // namespace

int main() {
  fill_boot_tables();
  Value* cpu = &sqlos::g_cpu.c0[0];
  for (int k = 0; k < 21; ++k) cpu[k] = Value::i(0);
  cpu[20] = Value::i(kRoot);
  sqlos::g_cpu.count = 1;
  sqlos::g_hosted_kb_active = true;
  sqlos_program(on_row, on_header, nullptr);
  settle();
  std::string line;
  while (std::getline(std::cin, line)) {
    for (char c : line) type(c);
    key(28);
    std::cout.flush();
    if (!settle()) {
      std::cout << "HUNG\n";
      return 1;
    }
  }
}
