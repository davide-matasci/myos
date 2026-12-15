/* the users are the security policy's (docs/security.md):
 * /proc/sys/security/users lists them, one "uid name home groups" line
 * each; the kernel says who the caller is (the getuid call), and
 * /proc/self/ctx its name ("uid user domain"). There is one group, root
 * (gid 0). */

#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <pwd.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "myos_syscalls.h"
#include "libc.h"

#define MYOS_USERS_FILE "/proc/sys/security/users"
#define MYOS_CTX_FILE "/proc/self/ctx"

/* The whole of a small /proc file into buf (NUL-terminated); its length. */
static int myos_read_text(const char *path, char *buf, size_t size) {
    int fd = open(path, O_RDONLY);
    size_t n = 0;
    ssize_t r;
    if (fd < 0) {
        return -1;
    }
    while (n + 1 < size && (r = read(fd, buf + n, size - 1 - n)) > 0) {
        n += (size_t)r;
    }
    close(fd);
    buf[n] = '\0';
    return (int)n;
}

static char pw_name_buf[64];
static char pw_dir_buf[256];
static struct passwd pwd_ent = {
    .pw_name = pw_name_buf,
    .pw_passwd = "",
    .pw_uid = 0,
    .pw_gid = 0,
    .pw_gecos = pw_name_buf,
    .pw_dir = pw_dir_buf,
    .pw_shell = "/bin/custom/sh",
};

/* The user on line `index` (index >= 0), or with uid `uid` (name NULL), or
 * named `name`: filled into pwd_ent. */
static struct passwd *myos_find_user(int index, uid_t uid, const char *name) {
    char users[4096];
    char *line;
    char *next;
    int i = 0;
    if (myos_read_text(MYOS_USERS_FILE, users, sizeof users) < 0) {
        return NULL;
    }
    for (line = users; *line != '\0'; line = next, i++) {
        char *f[3];
        int nf = 0;
        char *p = line;
        next = strchr(line, '\n');
        if (next != NULL) {
            *next++ = '\0';
        } else {
            next = line + strlen(line);
        }
        while (nf < 3 && *p != '\0') {
            while (*p == ' ') {
                *p++ = '\0';
            }
            if (*p == '\0') {
                break;
            }
            f[nf++] = p;
            while (*p != '\0' && *p != ' ') {
                p++;
            }
            if (*p == ' ') {
                *p++ = '\0';
            }
        }
        if (nf < 3) {
            continue;
        }
        if (index >= 0 ? i != index
                       : name != NULL ? strcmp(f[1], name) != 0 : (uid_t)strtoul(f[0], NULL, 10) != uid) {
            continue;
        }
        if (strlen(f[1]) >= sizeof pw_name_buf || strlen(f[2]) >= sizeof pw_dir_buf) {
            return NULL;
        }
        strcpy(pw_name_buf, f[1]);
        strcpy(pw_dir_buf, f[2]);
        pwd_ent.pw_uid = (uid_t)strtoul(f[0], NULL, 10);
        return &pwd_ent;
    }
    return NULL;
}

/* The caller's uid, the kernel's own word (the getuid call). Not
 * /proc/self/ctx's: a namespace stands before that name, and may lack it
 * or show another file there (a bind, a chroot's own tree), which would
 * make any user root, or root another user, in the eyes of its program. */
static uid_t myos_uid(void) {
    return (uid_t)myos_syscall0(MYOS_SYS_GETUID);
}

/* The caller's user name: /proc/self/ctx's ("uid user domain"), when the
 * file speaks of the caller's uid; "root" for root without it (no policy,
 * where the file says `-`, or a namespace without the file). NULL for
 * another user whose namespace does not show their own context. */
static char ctx_name[64];
static const char *myos_login(void) {
    char ctx[128];
    char *sp;
    char *end;
    uid_t uid = myos_uid();
    if (myos_read_text(MYOS_CTX_FILE, ctx, sizeof ctx) > 0 && ctx[0] >= '0' && ctx[0] <= '9'
        && (uid_t)strtoul(ctx, NULL, 10) == uid) {
        sp = strchr(ctx, ' ');
        end = sp != NULL ? strchr(sp + 1, ' ') : NULL;
        if (end != NULL && end > sp + 1 && (size_t)(end - sp - 1) < sizeof ctx_name) {
            memcpy(ctx_name, sp + 1, (size_t)(end - sp - 1));
            ctx_name[end - sp - 1] = '\0';
            return ctx_name;
        }
    }
    if (uid != 0) {
        return NULL;
    }
    strcpy(ctx_name, "root");
    return ctx_name;
}

uid_t __myos_getuid(void) {
    return myos_uid();
}

uid_t __myos_geteuid(void) {
    return myos_uid();
}

/* An exec never changes the user (a transition changes the domain only,
 * docs/security.md): a program always runs with its caller's ids, and
 * glob trusts $HOME for `~`. */
int __myos_issetugid(void) {
    return 0;
}

char *__myos_getlogin(void) {
    const char *name = myos_login();
    if (name == NULL) {
        errno = ENOENT;
    }
    return (char *)name;
}

int __myos_getlogin_r(char *buf, size_t bufsize) {
    const char *name = myos_login();
    size_t n;
    if (buf == NULL || bufsize == 0) {
        return EINVAL;
    }
    if (name == NULL) {
        return ENOENT;
    }
    n = strlen(name) + 1;
    if (bufsize < n) {
        return ERANGE;
    }
    memcpy(buf, name, n);
    return 0;
}

int myos_setuser(const char *name, const char *password) {
    char buf[256];
    size_t nl = name != NULL ? strlen(name) : 0;
    size_t pl = password != NULL ? strlen(password) : 0;
    if (nl == 0 || nl + 1 + pl > sizeof buf) {
        errno = EINVAL;
        return -1;
    }
    memcpy(buf, name, nl);
    buf[nl] = '\0';
    if (pl != 0) {
        memcpy(buf + nl + 1, password, pl);
    }
    if (myos_syscall2(MYOS_SYS_SETUSER, (long)(uintptr_t)buf, (long)(nl + 1 + pl)) == (long)MYOS_SYSERR) {
        errno = EPERM;
        return -1;
    }
    return 0;
}

int myos_ns(const char *spec) {
    if (spec == NULL || myos_syscall2(MYOS_SYS_NS, (long)(uintptr_t)spec, (long)strlen(spec)) == (long)MYOS_SYSERR) {
        errno = EPERM;
        return -1;
    }
    return 0;
}

int myos_policy_load(const char *path) {
    if (path == NULL
        || myos_syscall2(MYOS_SYS_POLICY_LOAD, (long)(uintptr_t)path, (long)strlen(path)) == (long)MYOS_SYSERR) {
        errno = EPERM;
        return -1;
    }
    return 0;
}

static struct group grp_root = {
    .gr_name = "root",
    .gr_passwd = "*",
    .gr_gid = 0,
    .gr_mem = (char *[]){ "root", NULL },
};

struct passwd *
__myos_getpwuid(uid_t uid)
{
    return myos_find_user(-1, uid, NULL);
}

struct passwd *
__myos_getpwnam(const char *name)
{
    return name != NULL ? myos_find_user(-1, 0, name) : NULL;
}

struct group *
__myos_getgrgid(gid_t gid)
{
    if (gid == grp_root.gr_gid) {
        return &grp_root;
    }
    return NULL;
}

struct group *
__myos_getgrnam(const char *name)
{
    if (name != NULL && strcmp(name, grp_root.gr_name) == 0) {
        return &grp_root;
    }
    return NULL;
}

/* The policy's users in order: setpwent rewinds, getpwent walks them. */
static int pwd_pos = 0;

void
__myos_setpwent(void)
{
    pwd_pos = 0;
}

struct passwd *
__myos_getpwent(void)
{
    struct passwd *p = myos_find_user(pwd_pos, 0, NULL);
    if (p != NULL) {
        pwd_pos++;
    }
    return p;
}

void
__myos_endpwent(void)
{
    pwd_pos = 0;
}

/* The set-id calls (setuid, seteuid, setgid, setegid, setgroups and
 * initgroups in both libcs). A process's user is the kernel's and changes
 * through myos_setuser alone (docs/security.md); its one group is root.
 * Asking for the id the process has succeeds, as nothing is to change;
 * any other id is EPERM, so that a program giving up its rights this way
 * is not told it did while it runs on as the user it was. The uid is the
 * kernel's (myos_uid): what the namespace shows at /proc/self/ctx, or
 * that it shows nothing, changes no answer. */
int
__myos_setuid(uid_t uid)
{
    if (uid != myos_uid()) {
        errno = EPERM;
        return -1;
    }
    return 0;
}

int
__myos_setgid(gid_t gid)
{
    if (gid != grp_root.gr_gid) {
        errno = EPERM;
        return -1;
    }
    return 0;
}

/* The supplementary groups: none, or the process's own group again (what
 * a program dropping its rights sets beside setgid, and initgroups for a
 * user of the one group). */
int
__myos_setgroups(size_t n, const gid_t *list)
{
    size_t i;
    if (n != 0 && list == NULL) {
        errno = EFAULT;
        return -1;
    }
    for (i = 0; i < n; i++) {
        if (list[i] != grp_root.gr_gid) {
            errno = EPERM;
            return -1;
        }
    }
    return 0;
}

/* One-entry group database (root), same contract as pwd for setgrent. */
static int grp_pos = 0;

void
__myos_setgrent(void)
{
    grp_pos = 0;
}

struct group *
__myos_getgrent(void)
{
    if (grp_pos == 0) {
        grp_pos = 1;
        return &grp_root;
    }
    return NULL;
}

void
__myos_endgrent(void)
{
    grp_pos = 0;
}

/* Pack a C string into *buf / *buflen; advance both. Returns 0 or ERANGE. */
static int
pack_str(char **dst, char **buf, size_t *buflen, const char *src)
{
    size_t n = strlen(src) + 1;
    if (*buflen < n) {
        return ERANGE;
    }
    memcpy(*buf, src, n);
    *dst = *buf;
    *buf += n;
    *buflen -= n;
    return 0;
}

static int
pack_passwd(struct passwd *dst, char *buf, size_t buflen, const struct passwd *src)
{
    char *p = buf;
    size_t left = buflen;
    if (pack_str(&dst->pw_name, &p, &left, src->pw_name) != 0
        || pack_str(&dst->pw_passwd, &p, &left, src->pw_passwd) != 0
        || pack_str(&dst->pw_gecos, &p, &left, src->pw_gecos) != 0
        || pack_str(&dst->pw_dir, &p, &left, src->pw_dir) != 0
        || pack_str(&dst->pw_shell, &p, &left, src->pw_shell) != 0) {
        return ERANGE;
    }
    dst->pw_uid = src->pw_uid;
    dst->pw_gid = src->pw_gid;
    return 0;
}

int
__myos_getpwuid_r(uid_t uid, struct passwd *pwd, char *buf, size_t buflen,
           struct passwd **result)
{
    if (pwd == NULL || buf == NULL || result == NULL) {
        return EINVAL;
    }
    const struct passwd *found = __myos_getpwuid(uid);
    if (found == NULL) {
        *result = NULL;
        return 0;
    }
    if (pack_passwd(pwd, buf, buflen, found) != 0) {
        *result = NULL;
        return ERANGE;
    }
    *result = pwd;
    return 0;
}

int
__myos_getpwnam_r(const char *name, struct passwd *pwd, char *buf, size_t buflen,
           struct passwd **result)
{
    if (pwd == NULL || buf == NULL || result == NULL) {
        return EINVAL;
    }
    const struct passwd *found = __myos_getpwnam(name);
    if (found == NULL) {
        *result = NULL;
        return 0;
    }
    if (pack_passwd(pwd, buf, buflen, found) != 0) {
        *result = NULL;
        return ERANGE;
    }
    *result = pwd;
    return 0;
}

static int
pack_group(struct group *dst, char *buf, size_t buflen, const struct group *src)
{
    char *p = buf;
    size_t left = buflen;
    char *mem_name;
    char **mem;
    size_t ptr_bytes;

    if (pack_str(&dst->gr_name, &p, &left, src->gr_name) != 0
        || pack_str(&dst->gr_passwd, &p, &left, src->gr_passwd) != 0
        || pack_str(&mem_name, &p, &left, "root") != 0) {
        return ERANGE;
    }
    /* Align pointer table for the architecture. */
    {
        uintptr_t al = (uintptr_t)p;
        uintptr_t pad = (sizeof(void *) - (al % sizeof(void *))) % sizeof(void *);
        if (left < pad) {
            return ERANGE;
        }
        p += pad;
        left -= pad;
    }
    ptr_bytes = 2 * sizeof(char *);
    if (left < ptr_bytes) {
        return ERANGE;
    }
    mem = (char **)(void *)p;
    mem[0] = mem_name;
    mem[1] = NULL;
    dst->gr_mem = mem;
    dst->gr_gid = src->gr_gid;
    return 0;
}

int
__myos_getgrgid_r(gid_t gid, struct group *grp, char *buf, size_t buflen,
           struct group **result)
{
    if (grp == NULL || buf == NULL || result == NULL) {
        return EINVAL;
    }
    if (gid != grp_root.gr_gid) {
        *result = NULL;
        return 0;
    }
    if (pack_group(grp, buf, buflen, &grp_root) != 0) {
        *result = NULL;
        return ERANGE;
    }
    *result = grp;
    return 0;
}

int
__myos_getgrnam_r(const char *name, struct group *grp, char *buf, size_t buflen,
           struct group **result)
{
    if (grp == NULL || buf == NULL || result == NULL) {
        return EINVAL;
    }
    if (name == NULL || strcmp(name, grp_root.gr_name) != 0) {
        *result = NULL;
        return 0;
    }
    if (pack_group(grp, buf, buflen, &grp_root) != 0) {
        *result = NULL;
        return ERANGE;
    }
    *result = grp;
    return 0;
}

MYOS_ALIAS(getuid)
MYOS_ALIAS(geteuid)
MYOS_ALIAS(issetugid)
MYOS_ALIAS(getlogin)
MYOS_ALIAS(getlogin_r)
MYOS_ALIAS(getpwuid)
MYOS_ALIAS(getpwnam)
MYOS_ALIAS(getgrgid)
MYOS_ALIAS(getgrnam)
MYOS_ALIAS(setpwent)
MYOS_ALIAS(getpwent)
MYOS_ALIAS(endpwent)
MYOS_ALIAS(setgrent)
MYOS_ALIAS(getgrent)
MYOS_ALIAS(endgrent)
MYOS_ALIAS(getpwuid_r)
MYOS_ALIAS(getpwnam_r)
MYOS_ALIAS(getgrgid_r)
MYOS_ALIAS(getgrnam_r)
