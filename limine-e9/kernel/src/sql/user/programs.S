# The programs, for ring 3. tables.py assembles them and puts their bytes into
# kernel.sql, as rows of `code`.
#
# Each is mapped, read-only, at 0x400000, with a page of stack below 0x402000.
# A system call is `int $0x80` with its number in rax and its argument in rdi;
# what it returns is in rax. All that is a system call is a trigger.

.set SYS_WRITE,  1      # a character on the console
.set SYS_EXIT,   2
.set SYS_GETPID, 3
.set SYS_SLEEP,  4      # rdi hundredths of a second
.set SYS_FORK,   5      # 0 in the child, the child's pid in the parent
.set SYS_STEP,   6      # shell.sql: the next step of what was typed

.macro syscall_ number
    mov $\number, %eax
    int $0x80
.endm

.macro write char
    mov $\char, %edi
    syscall_ SYS_WRITE
.endm

.macro spin count
    mov $\count, %rcx
1:  dec %rcx
    jnz 1b
.endm

# Never gives the CPU up: only the timer takes it away.
.section HARE, "ax"
1:  inc %rbx
    jmp 1b

# The same program. How much it gets is its weight's doing.
.section TORTOISE, "ax"
1:  inc %rbx
    jmp 1b

# Sleeps nearly all the time; writes its pid's last digit when it wakes.
.section CLOCK, "ax"
    syscall_ SYS_GETPID
    xor %edx, %edx
    mov $10, %ecx
    div %rcx
    lea 48(%rdx), %rbx
1:  mov %rbx, %rdi
    syscall_ SYS_WRITE
    mov $50, %edi
    syscall_ SYS_SLEEP
    jmp 1b

# Works for a while and exits.
.section WORKER, "ax"
    spin 3000000000
    write 'D'
    write 'O'
    write 'N'
    write 'E'
    write ' '
    syscall_ SYS_EXIT

# Works for a while and writes through a null pointer.
.section CRASHER, "ax"
    spin 2000000000
    movq $1, 0
    jmp .

# Tries to turn the interrupts off, which is not a process's to do.
.section VANDAL, "ax"
    cli
    jmp .

# Forks three times over, so that there are eight; each carries, in a register
# and on its stack, which of them it is, writes that as a letter and exits.
.section FAMILY, "ax"
    xor %ebx, %ebx
    push $'A'
    mov $3, %ebp
1:  syscall_ SYS_FORK
    add %rbx, %rbx
    test %rax, %rax
    jnz 2f
    inc %rbx
2:  dec %ebp
    jnz 1b
    mov %rbx, %rcx
    shl $29, %rcx           # they end one after the other
    add $300000000, %rcx
3:  dec %rcx
    jnz 3b
    pop %rdi
    add %rbx, %rdi
    syscall_ SYS_WRITE
    syscall_ SYS_EXIT

# What it says. It gets as many as there are lines, and no further.
.section BOMB, "ax"
1:  syscall_ SYS_FORK
    jmp 1b

# A trigger has no loops. So what takes many steps is a process that asks for
# the next one until there is none, and then stands still until there is.
.section SHELL, "ax"
1:  syscall_ SYS_STEP
    jmp 1b

# What a program written in SQL runs on. (It has a nop so that
# tests/shell_driver.cpp can tell it from the shell.)
.section RUNNER, "ax"
1:  syscall_ SYS_STEP
    nop
    jmp 1b
