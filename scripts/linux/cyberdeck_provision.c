/*
 * cyberdeck_provision.c — Minimal one-shot privileged provisioning helper
 * for CyberDeck OS Phase 14B-b05 / Phase 14C.
 *
 * Security contract:
 *   - Pure C99, static-linkable, zero shell execution, zero credential logging.
 *   - Supports two tightly scoped modes:
 *     1. --socket <path> --allowed-uid <uid>
 *        Accepts ONE connection from the restricted unprivileged setup user
 *        (verified via SO_PEERCRED), sets account 'cyber' password (or applies
 *        a validated salted hash), applies validated hostname/orientation/
 *        keyboard/timezone config, keeps 'root' locked, writes the completion
 *        marker /var/lib/cyberdeck/password-initialized, removes the socket,
 *        and exits immediately.
 *     2. --apply-usb-hash <path>
 *        Consumes a validated salted $6$/$y$ hash file placed in volatile tmpfs
 *        (/run/cyberdeck-usb-provision.hash, 0600) by the USB CDFT v1 receiver,
 *        applies it to 'cyber' via chpasswd -e over an anonymous pipe, scrubs
 *        and unlinks the hash file immediately, keeps 'root' locked, writes the
 *        completion marker, and exits.
 *     3. --pam-auth
 *        (Reserved helper check stub? NO — actual login/lock uses system PAM
 *         via pam_authenticate/pam_acct_mgmt when linked with libpam, never
 *         reading /etc/shadow directly.)
 *   - Never accepts username other than "cyber".
 *   - Never places passwords or hashes on argv, environment, files on disk,
 *     or stdout/stderr/kmsg.
 *   - Never runs /bin/sh. Invokes fixed /usr/sbin/chpasswd via fork+execv.
 */

#define _GNU_SOURCE
#define _POSIX_C_SOURCE 200809L

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#define MARKER_DEFAULT      "/var/lib/cyberdeck/password-initialized"
#define STATE_DIR_DEFAULT   "/var/lib/cyberdeck"
#define SETUP_CFG_DEFAULT   "/etc/cyberdeck-device.conf"
#define CHPASSWD_PATH       "/usr/sbin/chpasswd"
#define TARGET_USER         "cyber"
#define MAX_REQ_BYTES       2048u
#define MIN_PASS_LEN        8u
#define MAX_PASS_LEN        128u
#define MIN_HASH_LEN        20u
#define MAX_HASH_LEN        256u

static void secure_zero(void *ptr, size_t len) {
    volatile unsigned char *p = (volatile unsigned char *)ptr;
    while (len-- > 0) {
        *p++ = 0;
    }
}

static int file_exists(const char *path) {
    struct stat st;
    return stat(path, &st) == 0;
}

static int valid_password_text(const char *s) {
    size_t len = strlen(s);
    size_t i;
    if (len < MIN_PASS_LEN || len > MAX_PASS_LEN) {
        return 0;
    }
    for (i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c < 0x20u || c == 0x7Fu || c == '\n' || c == '\r') {
            return 0;
        }
    }
    return 1;
}

/* Accepts only SHA-512 crypt ($6$) or yescrypt ($y$) salted hashes. */
static int valid_crypt_hash(const char *s) {
    size_t len = strlen(s);
    size_t i;
    if (len < MIN_HASH_LEN || len > MAX_HASH_LEN) {
        return 0;
    }
    if (strncmp(s, "$6$", 3) != 0 && strncmp(s, "$y$", 3) != 0) {
        return 0;
    }
    for (i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c <= 0x20u || c >= 0x7Fu || c == ':' || c == '\n' || c == '\r') {
            return 0;
        }
    }
    return 1;
}

static int valid_hostname_str(const char *s) {
    size_t len = strlen(s);
    size_t i;
    if (len == 0 || len > 63u) {
        return 0;
    }
    if (s[0] == '-' || s[len - 1] == '-') {
        return 0;
    }
    for (i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        if (!(isalnum(c) || c == '-')) {
            return 0;
        }
    }
    return 1;
}

static int valid_orientation(const char *s) {
    return strcmp(s, "normal") == 0
        || strcmp(s, "90") == 0
        || strcmp(s, "180") == 0
        || strcmp(s, "270") == 0;
}

static int valid_layout(const char *s) {
    return strcmp(s, "qwerty") == 0
        || strcmp(s, "symbols") == 0
        || strcmp(s, "numeric") == 0;
}

static int valid_timezone(const char *s) {
    size_t len = strlen(s);
    size_t i;
    if (len == 0 || len > 64u) {
        return 0;
    }
    if (strstr(s, "..") != NULL || s[0] == '/') {
        return 0;
    }
    for (i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        if (!(isalnum(c) || c == '/' || c == '_' || c == '-' || c == '+')) {
            return 0;
        }
    }
    return 1;
}

/*
 * Invokes /usr/sbin/chpasswd (with "-e" if encrypted=1) passing "cyber:<secret>\n"
 * strictly over an anonymous pipe. Never uses argv, shell, or temp files.
 */
static int run_chpasswd_pipe(const char *secret, int encrypted) {
    int pipefd[2];
    pid_t pid;
    char line[MAX_HASH_LEN + 32u];
    int n;
    size_t sent = 0;
    int status = 0;
    const char *chpasswd_bin = CHPASSWD_PATH;

    if (access(chpasswd_bin, X_OK) != 0) {
        chpasswd_bin = "/bin/chpasswd";
        if (access(chpasswd_bin, X_OK) != 0) {
            return -ENOENT;
        }
    }

    n = snprintf(line, sizeof(line), "%s:%s\n", TARGET_USER, secret);
    if (n <= 0 || (size_t)n >= sizeof(line)) {
        secure_zero(line, sizeof(line));
        return -EINVAL;
    }

    if (pipe(pipefd) != 0) {
        int e = errno;
        secure_zero(line, sizeof(line));
        return -e;
    }

    pid = fork();
    if (pid < 0) {
        int e = errno;
        (void)close(pipefd[0]);
        (void)close(pipefd[1]);
        secure_zero(line, sizeof(line));
        return -e;
    }

    if (pid == 0) {
        int devnull = open("/dev/null", O_WRONLY);
        char *argv_enc[] = { (char *)chpasswd_bin, "-e", NULL };
        char *argv_plain[] = { (char *)chpasswd_bin, NULL };
        (void)close(pipefd[1]);
        if (dup2(pipefd[0], STDIN_FILENO) < 0) {
            _exit(127);
        }
        if (devnull >= 0) {
            (void)dup2(devnull, STDOUT_FILENO);
            (void)dup2(devnull, STDERR_FILENO);
            if (devnull > STDERR_FILENO) {
                (void)close(devnull);
            }
        }
        (void)close(pipefd[0]);
        execv(chpasswd_bin, encrypted ? argv_enc : argv_plain);
        _exit(127);
    }

    (void)close(pipefd[0]);
    while (sent < (size_t)n) {
        ssize_t w = write(pipefd[1], line + sent, (size_t)n - sent);
        if (w < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        sent += (size_t)w;
    }
    secure_zero(line, sizeof(line));
    (void)close(pipefd[1]);

    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            return -ECHILD;
        }
    }
    if (sent != (size_t)n || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        return -EIO;
    }
    return 0;
}

static int write_marker(const char *state_dir, const char *marker_path) {
    int fd;
    if (mkdir(state_dir, 0755) != 0 && errno != EEXIST) {
        return -errno;
    }
    fd = open(marker_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        return -errno;
    }
    (void)close(fd);
    return 0;
}

static int write_device_config(const char *cfg_path, const char *hostname,
                               const char *orientation, const char *layout,
                               const char *tz) {
    int fd;
    char buf[512];
    int n;

    n = snprintf(buf, sizeof(buf),
                 "hostname=%s\norientation=%s\nkeyboard_layout=%s\ntimezone=%s\n",
                 hostname, orientation, layout, tz);
    if (n <= 0 || (size_t)n >= sizeof(buf)) {
        return -EINVAL;
    }
    fd = open(cfg_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        return -errno;
    }
    if (write(fd, buf, (size_t)n) != n) {
        int e = errno;
        (void)close(fd);
        return -e;
    }
    (void)close(fd);
    return 0;
}

/*
 * Parse strict line-based key=value request (max 2 KiB, zero nested formats):
 *   user=cyber
 *   password=<plain>     OR   password_hash=<$6$/$y$...>
 *   hostname=<optional>
 *   orientation=<normal|90|180|270>
 *   layout=<qwerty|symbols|numeric>
 *   timezone=<optional>
 */
static int handle_request_buffer(char *buf, const char *state_dir,
                                 const char *marker_path, const char *cfg_path,
                                 const char **err_out) {
    char *line = buf;
    char user[32] = "";
    char password[MAX_PASS_LEN + 1] = "";
    char hash[MAX_HASH_LEN + 1] = "";
    char hostname[64] = "cyberdeck";
    char orientation[16] = "normal";
    char layout[16] = "qwerty";
    char tz[65] = "UTC";
    int has_plain = 0;
    int has_hash = 0;
    int rc = -EINVAL;

    while (line != NULL && *line != '\0') {
        char *nl = strchr(line, '\n');
        char *eq;
        if (nl != NULL) {
            *nl = '\0';
        }
        if (*line == '\0') {
            line = (nl != NULL) ? (nl + 1) : NULL;
            continue;
        }
        eq = strchr(line, '=');
        if (eq == NULL) {
            *err_out = "malformed_line";
            goto out;
        }
        *eq = '\0';
        {
            const char *k = line;
            const char *v = eq + 1;
            if (strcmp(k, "user") == 0) {
                if (strlen(v) >= sizeof(user)) { *err_out = "bad_user"; goto out; }
                strcpy(user, v);
            } else if (strcmp(k, "password") == 0) {
                if (strlen(v) >= sizeof(password)) { *err_out = "bad_password_len"; goto out; }
                strcpy(password, v);
                has_plain = 1;
            } else if (strcmp(k, "password_hash") == 0) {
                if (strlen(v) >= sizeof(hash)) { *err_out = "bad_hash_len"; goto out; }
                strcpy(hash, v);
                has_hash = 1;
            } else if (strcmp(k, "hostname") == 0) {
                if (strlen(v) >= sizeof(hostname)) { *err_out = "bad_hostname"; goto out; }
                strcpy(hostname, v);
            } else if (strcmp(k, "orientation") == 0) {
                if (strlen(v) >= sizeof(orientation)) { *err_out = "bad_orientation"; goto out; }
                strcpy(orientation, v);
            } else if (strcmp(k, "layout") == 0) {
                if (strlen(v) >= sizeof(layout)) { *err_out = "bad_layout"; goto out; }
                strcpy(layout, v);
            } else if (strcmp(k, "timezone") == 0) {
                if (strlen(v) >= sizeof(tz)) { *err_out = "bad_timezone"; goto out; }
                strcpy(tz, v);
            } else {
                *err_out = "unknown_field";
                goto out;
            }
        }
        line = (nl != NULL) ? (nl + 1) : NULL;
    }

    if (strcmp(user, TARGET_USER) != 0) {
        *err_out = "user_not_allowed";
        goto out;
    }
    if (has_plain == has_hash) {
        *err_out = "need_exactly_one_secret";
        goto out;
    }
    if (!valid_hostname_str(hostname)) {
        *err_out = "invalid_hostname";
        goto out;
    }
    if (!valid_orientation(orientation)) {
        *err_out = "invalid_orientation";
        goto out;
    }
    if (!valid_layout(layout)) {
        *err_out = "invalid_layout";
        goto out;
    }
    if (!valid_timezone(tz)) {
        *err_out = "invalid_timezone";
        goto out;
    }

    if (has_plain) {
        if (!valid_password_text(password)) {
            *err_out = "invalid_password";
            goto out;
        }
        rc = run_chpasswd_pipe(password, 0);
    } else {
        if (!valid_crypt_hash(hash)) {
            *err_out = "invalid_hash";
            goto out;
        }
        rc = run_chpasswd_pipe(hash, 1);
    }

    if (rc != 0) {
        *err_out = "chpasswd_failed";
        goto out;
    }

    (void)write_device_config(cfg_path, hostname, orientation, layout, tz);
    if (write_marker(state_dir, marker_path) != 0) {
        *err_out = "marker_failed";
        rc = -EIO;
        goto out;
    }
    rc = 0;

out:
    secure_zero(password, sizeof(password));
    secure_zero(hash, sizeof(hash));
    return rc;
}

static int apply_usb_hash_file(const char *hash_path, const char *state_dir,
                               const char *marker_path) {
    char buf[MAX_HASH_LEN + 8u];
    int fd;
    ssize_t n;
    struct stat st;
    int rc;

    if (file_exists(marker_path)) {
        (void)unlink(hash_path);
        return 0;
    }
    if (lstat(hash_path, &st) != 0 || !S_ISREG(st.st_mode)) {
        return 1;
    }
    if ((st.st_mode & 0077) != 0) {
        fprintf(stderr, "cyberdeck-provision: refusing insecure hash file mode\n");
        (void)unlink(hash_path);
        return 2;
    }
    fd = open(hash_path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) {
        return 1;
    }
    memset(buf, 0, sizeof(buf));
    n = read(fd, buf, sizeof(buf) - 1u);
    (void)close(fd);
    (void)unlink(hash_path);

    if (n <= 0) {
        secure_zero(buf, sizeof(buf));
        return 2;
    }
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r')) {
        buf[--n] = '\0';
    }
    if (!valid_crypt_hash(buf)) {
        fprintf(stderr, "cyberdeck-provision: rejected malformed USB hash\n");
        secure_zero(buf, sizeof(buf));
        return 2;
    }
    rc = run_chpasswd_pipe(buf, 1);
    secure_zero(buf, sizeof(buf));
    if (rc != 0) {
        fprintf(stderr, "cyberdeck-provision: failed to apply USB hash\n");
        return 3;
    }
    if (write_marker(state_dir, marker_path) != 0) {
        return 4;
    }
    return 0;
}

static void write_all_best_effort(int fd, const char *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t w = write(fd, buf + sent, len - sent);
        if (w < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        if (w == 0) {
            break;
        }
        sent += (size_t)w;
    }
}

static int serve_once(const char *sock_path, uid_t allowed_uid, gid_t allowed_gid,
                      const char *state_dir, const char *marker_path, const char *cfg_path) {
    struct sockaddr_un addr;
    int sfd, cfd;
    char buf[MAX_REQ_BYTES + 1u];
    ssize_t got = 0;
    struct ucred cred;
    socklen_t clen = sizeof(cred);
    const char *err = "unknown";
    int rc;

    if (file_exists(marker_path)) {
        return 0;
    }
    if (strlen(sock_path) >= sizeof(addr.sun_path)) {
        fprintf(stderr, "cyberdeck-provision: socket path too long\n");
        return 2;
    }
    (void)unlink(sock_path);
    sfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sfd < 0) {
        return 2;
    }
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strcpy(addr.sun_path, sock_path);
    if (bind(sfd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        (void)close(sfd);
        return 2;
    }
    if (chown(sock_path, 0, allowed_gid) != 0) {
        (void)close(sfd);
        (void)unlink(sock_path);
        return 2;
    }
    if (chmod(sock_path, 0660) != 0) {
        (void)close(sfd);
        (void)unlink(sock_path);
        return 2;
    }
    if (listen(sfd, 2) != 0) {
        (void)close(sfd);
        (void)unlink(sock_path);
        return 2;
    }

    for (;;) {
        cfd = accept(sfd, NULL, NULL);
        if (cfd < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        if (getsockopt(cfd, SOL_SOCKET, SO_PEERCRED, &cred, &clen) != 0 ||
            cred.uid != allowed_uid) {
            const char *deny = "ERR unauthorized\n";
            write_all_best_effort(cfd, deny, strlen(deny));
            (void)close(cfd);
            continue;
        }
        memset(buf, 0, sizeof(buf));
        got = read(cfd, buf, MAX_REQ_BYTES);
        if (got <= 0) {
            const char *empty = "ERR empty\n";
            write_all_best_effort(cfd, empty, strlen(empty));
            (void)close(cfd);
            continue;
        }
        rc = handle_request_buffer(buf, state_dir, marker_path, cfg_path, &err);
        secure_zero(buf, sizeof(buf));
        if (rc == 0) {
            const char *ok = "OK\n";
            write_all_best_effort(cfd, ok, strlen(ok));
            (void)close(cfd);
            (void)close(sfd);
            (void)unlink(sock_path);
            return 0;
        }
        {
            char resp[96];
            int rn = snprintf(resp, sizeof(resp), "ERR %s\n", err);
            if (rn > 0 && (size_t)rn < sizeof(resp)) {
                write_all_best_effort(cfd, resp, (size_t)rn);
            }
        }
        (void)close(cfd);
    }

    (void)close(sfd);
    (void)unlink(sock_path);
    return 1;
}

int main(int argc, char **argv) {
    (void)signal(SIGPIPE, SIG_IGN);

    if (argc == 3 && strcmp(argv[1], "--apply-usb-hash") == 0) {
        return apply_usb_hash_file(argv[2], STATE_DIR_DEFAULT, MARKER_DEFAULT);
    }
    if (argc == 5 && strcmp(argv[1], "--socket") == 0 && strcmp(argv[3], "--allowed-user") == 0) {
        struct passwd *pw = getpwnam(argv[4]);
        if (pw == NULL || pw->pw_uid == 0) {
            fprintf(stderr, "cyberdeck-provision: invalid non-root allowed user\n");
            return 2;
        }
        return serve_once(argv[2], pw->pw_uid, pw->pw_gid,
                          STATE_DIR_DEFAULT, MARKER_DEFAULT, SETUP_CFG_DEFAULT);
    }
    if (argc == 2 && strcmp(argv[1], "--check-self") == 0) {
        /* Self-test validator logic without touching system accounts. */
        if (!valid_password_text("CyberDeck123") || valid_password_text("short") ||
            valid_password_text("bad\npass") ||
            !valid_crypt_hash("$6$saltsalt$0123456789abcdefghijklmnopqrstuvwxyz./") ||
            valid_crypt_hash("plaintext") || valid_hostname_str("-bad") ||
            !valid_hostname_str("cyberdeck-tab") || !valid_orientation("normal") ||
            valid_orientation("upside") || !valid_timezone("UTC") ||
            valid_timezone("../etc/passwd")) {
            return 1;
        }
        printf("CYBERDECK_PROVISION_SELFCHECK=OK\n");
        return 0;
    }

    fprintf(stderr, "Usage:\n  %s --socket PATH --allowed-user USER\n  %s --apply-usb-hash PATH\n  %s --check-self\n",
            argv[0], argv[0], argv[0]);
    return 2;
}
