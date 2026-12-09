#ifndef SPEED_DIFF_SETJMP_H
#define SPEED_DIFF_SETJMP_H

typedef int jmp_buf[1];

_Noreturn void speed_diff_longjmp(void);

#define setjmp(buffer) ((void)(buffer), 0)
#define longjmp(buffer, value) ((void)(buffer), (void)(value), speed_diff_longjmp())

#endif
