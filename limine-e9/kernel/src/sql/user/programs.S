# The programs processes.sql runs, in ring 3. tables.py assembles them and
# puts their bytes into processes.sql, as rows of `code`.
#
# Each is mapped, read-only, at 0x400000, with a page of stack below 0x402000.
# A system call is `int $0x80` with its number in rax and its argument in rdi;
# what it returns is in rax. All that is a system call is a trigger.

.set SYS_WRITE,  1      # a character on the console
.set SYS_EXIT,   2
.set SYS_GETPID, 3
.set SYS_SLEEP,  4      # rdi hundredths of a second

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
