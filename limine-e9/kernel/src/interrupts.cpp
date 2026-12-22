#include "interrupts.hpp"

namespace {

// Selectors, which the SQL program knows too: 8 is the kernel's code, and a
// process runs with cs = 35 (32 | 3) and ss = 27 (24 | 3).
constexpr std::uint16_t kKernelCode = 0x08;
constexpr std::uint16_t kTss = 0x28;

std::uint64_t gdt[7] = {
    0,
    0x00af9a000000ffff,  // 0x08 kernel code
    0x00cf92000000ffff,  // 0x10 kernel data
    0x00cff2000000ffff,  // 0x18 user data
    0x00affa000000ffff,  // 0x20 user code
    0, 0,                // 0x28 the TSS, filled in below
};

struct __attribute__((packed)) Tss {
    std::uint32_t reserved0;
    std::uint64_t rsp[3];
    std::uint64_t reserved1;
    std::uint64_t ist[7];
    std::uint64_t reserved2;
    std::uint16_t reserved3;
    std::uint16_t io_map;
};
Tss tss = {};

// Where the CPU goes when it leaves a process. The kernel is never
// interrupted while it uses it, so one is enough for all of them.
alignas(16) unsigned char kernel_stack[65536];

struct __attribute__((packed)) Gate {
    std::uint16_t offset_low;
    std::uint16_t selector;
    std::uint8_t ist;
    std::uint8_t type;
    std::uint16_t offset_mid;
    std::uint32_t offset_high;
    std::uint32_t reserved;
};
Gate idt[256] = {};

struct __attribute__((packed)) TablePointer {
    std::uint16_t limit;
    std::uint64_t base;
};

}

// One stub of 16 bytes for each vector: it pushes a zero where the CPU pushes
// no error code, so that every frame looks the same.
asm(R"(
.section .text
.balign 16
interrupt_stubs:
.set vector, 0
.rept 256
    .balign 16
    .if (vector == 8) || (vector >= 10 && vector <= 14) || (vector == 17) || (vector == 21) || (vector == 29) || (vector == 30)
    .else
        pushq $0
    .endif
    pushq $vector
    jmp interrupt_entry
    .set vector, vector + 1
.endr

interrupt_entry:
    push %rax
    push %rbx
    push %rcx
    push %rdx
    push %rsi
    push %rdi
    push %rbp
    push %r8
    push %r9
    push %r10
    push %r11
    push %r12
    push %r13
    push %r14
    push %r15
    cld
    mov %rsp, %rdi
    mov %rsp, %rbp
    and $-16, %rsp
    call interrupt_handler
    mov %rbp, %rsp
    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %r11
    pop %r10
    pop %r9
    pop %r8
    pop %rbp
    pop %rdi
    pop %rsi
    pop %rdx
    pop %rcx
    pop %rbx
    pop %rax
    add $16, %rsp
    iretq
)");

extern "C" const unsigned char interrupt_stubs[];

void interrupts_init() {
    const std::uint64_t t = reinterpret_cast<std::uint64_t>(&tss);
    tss.rsp[0] = reinterpret_cast<std::uint64_t>(kernel_stack + sizeof(kernel_stack));
    tss.io_map = sizeof(Tss);  // no port is a process's
    gdt[5] = (sizeof(Tss) - 1) | ((t & 0xffffff) << 16) | (std::uint64_t{0x89} << 40)
           | (((t >> 24) & 0xff) << 56);
    gdt[6] = t >> 32;

    const TablePointer gdtr = {sizeof(gdt) - 1, reinterpret_cast<std::uint64_t>(gdt)};
    asm volatile (
        "lgdt %0\n\t"
        "pushq %1\n\t"
        "leaq 1f(%%rip), %%rax\n\t"
        "pushq %%rax\n\t"
        "lretq\n"
        "1:\n\t"
        "movl $0x10, %%eax\n\t"
        "movl %%eax, %%ds\n\t"
        "movl %%eax, %%es\n\t"
        "movl %%eax, %%ss\n\t"
        "xorl %%eax, %%eax\n\t"
        "movl %%eax, %%fs\n\t"
        "movl %%eax, %%gs"
        : : "m"(gdtr), "i"(kKernelCode) : "rax", "memory");
    asm volatile ("ltr %0" : : "r"(kTss));

    for (unsigned i = 0; i < 256; ++i) {
        const std::uint64_t entry = reinterpret_cast<std::uint64_t>(interrupt_stubs) + i * 16;
        idt[i].offset_low = static_cast<std::uint16_t>(entry);
        idt[i].selector = kKernelCode;
        // An interrupt gate; `int 0x80` is the only one a process may name.
        idt[i].type = i == 0x80 ? 0xee : 0x8e;
        idt[i].offset_mid = static_cast<std::uint16_t>(entry >> 16);
        idt[i].offset_high = static_cast<std::uint32_t>(entry >> 32);
    }
    const TablePointer idtr = {sizeof(idt) - 1, reinterpret_cast<std::uint64_t>(idt)};
    asm volatile ("lidt %0" : : "m"(idtr));

    // The bootloader leaves the local APIC on with everything masked, the
    // 8259s' line included. Off (IA32_APIC_BASE, bits 10 and 11), that line
    // is the CPU's own again, and the program can drive them by their ports.
    std::uint32_t low, high;
    asm volatile ("rdmsr" : "=a"(low), "=d"(high) : "c"(0x1b));
    asm volatile ("wrmsr" : : "a"(low & ~0xc00u), "d"(high), "c"(0x1b));
}
