/*
 * What OpenBSD's patch takes from its own libc and mlibc does not have
 * (compat.c), included before each of its files (build.sh, -include).
 * pledge and unveil, which narrow what the program may do on OpenBSD,
 * have nothing to narrow here.
 */
#ifndef MYOS_PATCH_COMPAT_H
#define MYOS_PATCH_COMPAT_H

#include <stddef.h>
#include <stdio.h>

#define __dead __attribute__((__noreturn__))
#define pledge(promises, execpromises) 0
#define unveil(path, permissions) 0

typedef void (*sig_t)(int);

long long strtonum(const char *s, long long min, long long max, const char **errstr);
void *recallocarray(void *p, size_t old_n, size_t n, size_t size);
/* mlibc has the name, and no function behind it. */
#define fgetln myos_fgetln
char *fgetln(FILE *f, size_t *len);
void warnc(int code, const char *fmt, ...);

#endif
