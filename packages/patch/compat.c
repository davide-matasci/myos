/* The functions of compat.h. */
#include <errno.h>
#include <limits.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "compat.h"

/* A decimal number in [min, max], or 0 with *errstr saying what is wrong. */
long long
strtonum(const char *s, long long min, long long max, const char **errstr)
{
	char *end;
	long long n;

	if (errstr != NULL)
		*errstr = NULL;
	errno = 0;
	n = strtoll(s, &end, 10);
	if (min > max || end == s || *end != '\0') {
		if (errstr != NULL)
			*errstr = "invalid";
		errno = EINVAL;
		return 0;
	}
	if ((n == LLONG_MIN && errno == ERANGE) || n < min) {
		if (errstr != NULL)
			*errstr = "too small";
		errno = ERANGE;
		return 0;
	}
	if ((n == LLONG_MAX && errno == ERANGE) || n > max) {
		if (errstr != NULL)
			*errstr = "too large";
		errno = ERANGE;
		return 0;
	}
	return n;
}

/* An array of old_n members grown or shrunk to n, what is new of it zeroed. */
void *
recallocarray(void *p, size_t old_n, size_t n, size_t size)
{
	void *q;

	if (size != 0 && n > SIZE_MAX / size) {
		errno = ENOMEM;
		return NULL;
	}
	q = calloc(n ? n : 1, size ? size : 1);
	if (q == NULL)
		return NULL;
	if (p != NULL) {
		memcpy(q, p, (old_n < n ? old_n : n) * size);
		free(p);
	}
	return q;
}

/* The next line of f, its newline included, and its length: the caller's
 * until the next call. */
char *
fgetln(FILE *f, size_t *len)
{
	static char *line;
	static size_t size;
	ssize_t n = getline(&line, &size, f);

	if (n < 0)
		return NULL;
	*len = (size_t)n;
	return line;
}

/* warn(3) with the error given. */
void
warnc(int code, const char *fmt, ...)
{
	va_list ap;

	fputs("patch: ", stderr);
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fprintf(stderr, ": %s\n", strerror(code));
}
