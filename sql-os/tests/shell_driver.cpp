// Runs a kernel made of limine-e9/kernel/src/sql/ (the shell one) as an
// ordinary program: memory, the framebuffer in it, the keyboard controller,
// a disk and the CPU are pretended, everything else is the kernel's own SQL.
//
// Every line of stdin is typed, and what the shell prints for it goes to
// stdout. A trap kills this program with SIGILL, as it would the machine.
// SQLOS_DISK names a file that is the disk of the first ATA controller; the
// next run finds what this one left on it. SQLOS_DISK_WRITES=N has it fail
// every write after the first N.
// Build with -DSQLOS_HOSTED -DSQLOS_PHYS_BYTES=0x1000000, and the limits that
// limine-e9/kernel/GNUmakefile gives the kernel.

#include <cstdio>
#include <cstdlib>
#include <cstring>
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
// has page tables of its own. Who asks for steps is told by its code, which is
// mov $6, %eax; int $0x80; and in a program written in SQL a nop after it.
enum class Who { Other, Shell, Program };
Who running() {
  const long long root = sqlos::g_cpu.c20[0].as_int;
  if (root == kRoot) return Who::Other;
  const long long kernel_root = sqlos::g_hosted_cr3;
  sqlos::g_hosted_cr3 = root;
  const bool steps = sqlos::virt_load(kProgram) == 0xb8 &&
                     sqlos::virt_load(kProgram + 1) == 6;
  const bool nop = sqlos::virt_load(kProgram + 7) == 0x90;
  sqlos::g_hosted_cr3 = kernel_root;
  return !steps ? Who::Other : nop ? Who::Program : Who::Shell;
}

// Lets the machine run until the shell has waited for a key for a while: 60
// ticks. Programs in SQL get 20 steps a tick; everything else uses its time up.
bool settle() {
  int quiet = 0;
  int steps = 0;
  for (int i = 0; i < 100000; ++i) {
    const Who who = running();
    if (who == Who::Other || (who == Who::Program && ++steps % 20 == 0)) {
      interrupt(32);
      if (++quiet > 60) return true;
      continue;
    }
    sqlos::g_cpu.c0[0] = Value::i(6);
    interrupt(128);
    if (who == Who::Shell) quiet = 0;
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

// The first ATA controller's first drive, by its ports: IDENTIFY, READ and
// WRITE SECTORS of one sector, FLUSH CACHE.
struct Drive {
  std::FILE* file = nullptr;
  long sectors = 0;
  long writes_left = -1;  // -1: no limit
  unsigned char regs[8] = {};
  unsigned char status = 0x40;
  unsigned char data[512] = {};
  int at = 512;
  bool writing = false;
  int busy = 0;  // how often it still says so before anything else

  long lba() const {
    return regs[3] | regs[4] << 8 | regs[5] << 16 | (regs[6] & 15L) << 24;
  }
  void fail() { status = 0x41; at = 512; }
  void ready(bool write) { status = 0x48; at = 0; writing = write; }
  void command(int c) {
    status = 0x40;
    busy = 3;
    if (c == 0xec) {
      std::memset(data, 0, sizeof data);
      for (int k = 0; k < 4; ++k) {
        data[120 + k] = static_cast<unsigned char>(sectors >> (8 * k));
      }
      ready(false);
    } else if (c == 0x20 || c == 0x30) {
      if (regs[2] != 1 || lba() >= sectors) return fail();
      if (c == 0x30) return ready(true);
      std::fseek(file, lba() * 512, SEEK_SET);
      if (std::fread(data, 1, 512, file) != 512) return fail();
      ready(false);
    } else if (c == 0xe7) {
      std::fflush(file);
    } else {
      fail();
    }
  }
  unsigned read_word() {
    if (at >= 512 || writing || busy > 0) return 0xffff;
    const unsigned v = data[at] | data[at + 1] << 8;
    if ((at += 2) == 512) status = 0x40;
    return v;
  }
  void write_word(unsigned v) {
    if (at >= 512 || !writing) return;
    data[at] = static_cast<unsigned char>(v);
    data[at + 1] = static_cast<unsigned char>(v >> 8);
    if ((at += 2) < 512) return;
    if (writes_left == 0) return fail();
    if (writes_left > 0) --writes_left;
    std::fseek(file, lba() * 512, SEEK_SET);
    status = std::fwrite(data, 1, 512, file) == 512 ? 0x40 : 0x41;
    busy = 3;
  }
  // While it is busy its registers are not to be written, as on real ones.
  int read_status() { return busy > 0 ? (--busy, 0xd0) : status; }
};
Drive drive;

bool drive_in(sqlos::u16 port, sqlos::u64* value) {
  if (port < 0x1f0 || port > 0x1f7) return false;
  *value = port == 0x1f0 ? drive.read_word()
           : port == 0x1f7 ? drive.read_status() : drive.regs[port - 0x1f0];
  return true;
}
bool drive_out(sqlos::u16 port, sqlos::u64 value) {
  if (port == 0x3f6) return true;
  if (port < 0x1f0 || port > 0x1f7) return false;
  if (drive.busy > 0) return true;
  if (port == 0x1f0) drive.write_word(static_cast<unsigned>(value));
  else if (port == 0x1f7) drive.command(static_cast<int>(value));
  else drive.regs[port - 0x1f0] = static_cast<unsigned char>(value);
  return true;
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
  if (const char* path = std::getenv("SQLOS_DISK")) {
    drive.file = std::fopen(path, "r+b");
    if (drive.file == nullptr) return 2;
    std::fseek(drive.file, 0, SEEK_END);
    drive.sectors = std::ftell(drive.file) / 512;
    if (const char* n = std::getenv("SQLOS_DISK_WRITES")) {
      drive.writes_left = std::atol(n);
    }
    sqlos::g_hosted_device_in = drive_in;
    sqlos::g_hosted_device_out = drive_out;
  }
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
