#pragma once

#include <cstdint>

// The hardware half of interrupts: descriptor tables and the entry code.
// Everything decided about an interrupt — acknowledging it, whose turn it is,
// what a system call does, what becomes of a program that faults — is the SQL
// program's, in triggers on `interrupt`.

// What the entry code leaves on the stack, lowest address first. iretq goes
// back to whatever is in it by then.
struct InterruptFrame {
    std::uint64_t r15, r14, r13, r12, r11, r10, r9, r8;
    std::uint64_t rbp, rdi, rsi, rdx, rcx, rbx, rax;
    std::uint64_t vector, error;
    std::uint64_t rip, cs, rflags, rsp, ss;
};

// Loads the GDT, the TSS and the IDT. Interrupts stay disabled.
void interrupts_init();

// Called for every interrupt, with interrupts disabled. Defined in main.cpp.
extern "C" void interrupt_handler(InterruptFrame *frame);
