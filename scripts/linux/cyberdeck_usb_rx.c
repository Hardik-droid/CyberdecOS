/*
 * cyberdeck_usb_rx.c — Framed raw-binary USB CDC-ACM receiver for Phase 14B.
 *
 * Implements the fixed CDFT v1 binary protocol over a single persistent raw
 * TTY file descriptor (or --stdio for automated pipe/unit testing).
 *
 * Security & reliability contract:
 *   - Pure C99, static-linkable, zero shell execution, zero dynamic commands.
 *   - Single persistent open(..., O_RDWR | O_NOCTTY) with cfmakeraw() to avoid
 *     u_serial.c gs_close() drain stalls and kfifo resets.
 *   - Bounded chunks (<= 4096 bytes, fits inside 8192-byte u_serial kfifo).
 *   - IEEE 802.3 CRC-32 per frame (header[0..11] + payload).
 *   - Idempotent retry handling (seq == expected_seq - 1 re-ACKs safely).
 *   - Hard max-bytes cap from live MemAvailable check.
 *   - Exact byte-count verification on FINISH.
 *   - Cryptographic SHA-256 verification via direct execv of a fixed
 *     sha256sum binary (no shell, fixed argv).
 *   - Deletes output file on any size mismatch, SHA-256 mismatch, or abort.
 *   - Atomic status file updates (temp file + rename) for init display.
 */

#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#ifndef PATH_MAX
#define PATH_MAX 4096
#endif

#define CDFT_MAGIC          0x54464443u /* "CDFT" little-endian */
#define CDFT_VERSION        1u
#define CDFT_HDR_SIZE       16u
#define CDFT_MAX_CHUNK      4096u

#define OP_HELLO            0x01u
#define OP_DATA             0x02u
#define OP_FINISH           0x03u
#define OP_ABORT            0x04u

#define OP_READY            0x81u
#define OP_ACK              0x82u
#define OP_VERIFY           0x83u

#define ST_OK               0u
#define ST_BAD_MAGIC_OR_VER 1u
#define ST_BAD_LEN          2u
#define ST_BAD_CRC          3u
#define ST_BAD_SEQ          4u
#define ST_BAD_STAGE        5u
#define ST_TOO_LARGE        6u
#define ST_SIZE_MISMATCH    7u
#define ST_SHA256_MISMATCH  8u
#define ST_IO_ERROR         9u
#define ST_ABORTED          10u
#define ST_TIMEOUT          11u

#define STAGE_1K            1u
#define STAGE_1M            2u
#define STAGE_16M           3u
#define STAGE_ROOTFS        4u
#define STAGE_PROVISION     5u
#define HELLO_FLAG_EXPECT_PROVISION 0x01u

#define HELLO_PAYLOAD_SIZE  48u
#define READY_PAYLOAD_SIZE  16u
#define ACK_PAYLOAD_SIZE    12u
#define VERIFY_PAYLOAD_SIZE 44u
#define ABORT_PAYLOAD_SIZE  4u

#define SHA256_BYTES        32u

static uint32_t crc32_table[256];
static int crc32_ready = 0;

static void crc32_init(void) {
    uint32_t i, j, c;
    if (crc32_ready) {
        return;
    }
    for (i = 0; i < 256u; i++) {
        c = i;
        for (j = 0; j < 8u; j++) {
            if (c & 1u) {
                c = 0xEDB88320u ^ (c >> 1);
            } else {
                c >>= 1;
            }
        }
        crc32_table[i] = c;
    }
    crc32_ready = 1;
}

static uint32_t crc32_update(uint32_t crc, const uint8_t *buf, size_t len) {
    size_t i;
    for (i = 0; i < len; i++) {
        crc = crc32_table[(crc ^ buf[i]) & 0xFFu] ^ (crc >> 8);
    }
    return crc;
}

static uint32_t frame_crc32(const uint8_t hdr12[12], const uint8_t *payload, size_t len) {
    uint32_t crc = 0xFFFFFFFFu;
    crc32_init();
    crc = crc32_update(crc, hdr12, 12);
    if (len > 0 && payload != NULL) {
        crc = crc32_update(crc, payload, len);
    }
    return crc ^ 0xFFFFFFFFu;
}

static uint16_t get_le16(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t get_le32(const uint8_t *p) {
    return (uint32_t)p[0]
         | ((uint32_t)p[1] << 8)
         | ((uint32_t)p[2] << 16)
         | ((uint32_t)p[3] << 24);
}

static uint64_t get_le64(const uint8_t *p) {
    return (uint64_t)get_le32(p) | ((uint64_t)get_le32(p + 4) << 32);
}

static void put_le16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8) & 0xFFu);
}

static void put_le32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8) & 0xFFu);
    p[2] = (uint8_t)((v >> 16) & 0xFFu);
    p[3] = (uint8_t)((v >> 24) & 0xFFu);
}

static void put_le64(uint8_t *p, uint64_t v) {
    put_le32(p, (uint32_t)(v & 0xFFFFFFFFu));
    put_le32(p + 4, (uint32_t)((v >> 32) & 0xFFFFFFFFu));
}

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)(ts.tv_nsec / 1000000L);
}

static int read_exact_timeout(int fd, uint8_t *buf, size_t len, uint32_t timeout_ms) {
    size_t got = 0;
    uint64_t deadline = monotonic_ms() + (uint64_t)timeout_ms;

    while (got < len) {
        uint64_t now = monotonic_ms();
        uint64_t rem = (now < deadline) ? (deadline - now) : 0;
        fd_set rfds;
        struct timeval tv;
        int rc;

        if (rem == 0) {
            return -ETIMEDOUT;
        }
        FD_ZERO(&rfds);
        FD_SET(fd, &rfds);
        tv.tv_sec = (time_t)(rem / 1000u);
        tv.tv_usec = (suseconds_t)((rem % 1000u) * 1000u);
        rc = select(fd + 1, &rfds, NULL, NULL, &tv);
        if (rc < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -errno;
        }
        if (rc == 0) {
            return -ETIMEDOUT;
        }
        {
            ssize_t n = read(fd, buf + got, len - got);
            if (n < 0) {
                if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    continue;
                }
                return -errno;
            }
            if (n == 0) {
                return -EPIPE;
            }
            got += (size_t)n;
        }
    }
    return 0;
}

static int write_all_timeout(int fd, const uint8_t *buf, size_t len, uint32_t timeout_ms) {
    size_t sent = 0;
    uint64_t deadline = monotonic_ms() + (uint64_t)timeout_ms;

    while (sent < len) {
        uint64_t now = monotonic_ms();
        uint64_t rem = (now < deadline) ? (deadline - now) : 0;
        fd_set wfds;
        struct timeval tv;
        int rc;

        if (rem == 0) {
            return -ETIMEDOUT;
        }
        FD_ZERO(&wfds);
        FD_SET(fd, &wfds);
        tv.tv_sec = (time_t)(rem / 1000u);
        tv.tv_usec = (suseconds_t)((rem % 1000u) * 1000u);
        rc = select(fd + 1, NULL, &wfds, NULL, &tv);
        if (rc < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -errno;
        }
        if (rc == 0) {
            return -ETIMEDOUT;
        }
        {
            ssize_t n = write(fd, buf + sent, len - sent);
            if (n < 0) {
                if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    continue;
                }
                return -errno;
            }
            if (n == 0) {
                return -EPIPE;
            }
            sent += (size_t)n;
        }
    }
    return 0;
}

static int send_frame(int wfd, uint8_t opcode, uint32_t seq,
                      const uint8_t *payload, uint16_t len, uint32_t timeout_ms) {
    uint8_t hdr[CDFT_HDR_SIZE];
    int rc;

    put_le32(hdr, CDFT_MAGIC);
    hdr[4] = CDFT_VERSION;
    hdr[5] = opcode;
    put_le16(hdr + 6, len);
    put_le32(hdr + 8, seq);
    put_le32(hdr + 12, frame_crc32(hdr, payload, len));

    rc = write_all_timeout(wfd, hdr, sizeof(hdr), timeout_ms);
    if (rc != 0) {
        return rc;
    }
    if (len > 0 && payload != NULL) {
        rc = write_all_timeout(wfd, payload, len, timeout_ms);
        if (rc != 0) {
            return rc;
        }
    }
    return 0;
}

static int send_ready(int wfd, uint32_t seq, uint32_t status,
                      uint32_t max_chunk, uint64_t max_bytes, uint32_t timeout_ms) {
    uint8_t payload[READY_PAYLOAD_SIZE];
    put_le32(payload, status);
    put_le32(payload + 4, max_chunk);
    put_le64(payload + 8, max_bytes);
    return send_frame(wfd, OP_READY, seq, payload, sizeof(payload), timeout_ms);
}

static int send_ack(int wfd, uint32_t seq, uint32_t status,
                    uint64_t next_offset, uint32_t timeout_ms) {
    uint8_t payload[ACK_PAYLOAD_SIZE];
    put_le32(payload, status);
    put_le64(payload + 4, next_offset);
    return send_frame(wfd, OP_ACK, seq, payload, sizeof(payload), timeout_ms);
}

static int send_verify(int wfd, uint32_t seq, uint32_t status,
                       uint64_t actual_bytes, const uint8_t digest[SHA256_BYTES],
                       uint32_t timeout_ms) {
    uint8_t payload[VERIFY_PAYLOAD_SIZE];
    put_le32(payload, status);
    put_le64(payload + 4, actual_bytes);
    if (digest != NULL) {
        memcpy(payload + 12, digest, SHA256_BYTES);
    } else {
        memset(payload + 12, 0, SHA256_BYTES);
    }
    return send_frame(wfd, OP_VERIFY, seq, payload, sizeof(payload), timeout_ms);
}

static int recv_frame(int rfd, uint8_t *opcode, uint32_t *seq,
                      uint8_t *payload, uint16_t *payload_len,
                      uint32_t timeout_ms, uint32_t *err_status) {
    uint8_t hdr[CDFT_HDR_SIZE];
    uint32_t magic, expected_crc, actual_crc;
    uint16_t plen;
    int rc;

    *err_status = ST_OK;
    rc = read_exact_timeout(rfd, hdr, sizeof(hdr), timeout_ms);
    if (rc != 0) {
        *err_status = (rc == -ETIMEDOUT) ? ST_TIMEOUT : ST_IO_ERROR;
        return rc;
    }

    magic = get_le32(hdr);
    if (magic != CDFT_MAGIC || hdr[4] != CDFT_VERSION) {
        *err_status = ST_BAD_MAGIC_OR_VER;
        return -EPROTO;
    }

    plen = get_le16(hdr + 6);
    if (plen > CDFT_MAX_CHUNK) {
        *err_status = ST_BAD_LEN;
        return -EMSGSIZE;
    }

    if (plen > 0) {
        rc = read_exact_timeout(rfd, payload, plen, timeout_ms);
        if (rc != 0) {
            *err_status = (rc == -ETIMEDOUT) ? ST_TIMEOUT : ST_IO_ERROR;
            return rc;
        }
    }

    expected_crc = get_le32(hdr + 12);
    actual_crc = frame_crc32(hdr, payload, plen);
    if (actual_crc != expected_crc) {
        *err_status = ST_BAD_CRC;
        return -EBADMSG;
    }

    *opcode = hdr[5];
    *seq = get_le32(hdr + 8);
    *payload_len = plen;
    return 0;
}

static int hello_expect_provision = 0;

static void write_status_file(const char *path, const char *state, const char *stage,
                              uint64_t received, uint64_t total, uint32_t crc_retries,
                              const char *reason) {
    char tmp[PATH_MAX];
    size_t plen;
    int n, fd;
    char body[512];

    if (path == NULL || path[0] == '\0') {
        return;
    }
    plen = strlen(path);
    if (plen + 5u > sizeof(tmp)) {
        return;
    }
    memcpy(tmp, path, plen);
    memcpy(tmp + plen, ".tmp", 5u);
    n = snprintf(body, sizeof(body),
                 "state=%s\nstage=%s\nreceived_bytes=%" PRIu64 "\ntotal_bytes=%" PRIu64 "\ncrc_retries=%u\nprovision_expected=%d\nreason=%s\n",
                 state, stage, received, total, crc_retries, hello_expect_provision, reason);
    if (n <= 0 || (size_t)n >= sizeof(body)) {
        return;
    }
    fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) {
        return;
    }
    (void)write_all_timeout(fd, (const uint8_t *)body, (size_t)n, 1000u);
    (void)close(fd);
    (void)rename(tmp, path);
}

static int hex_val(char c) {
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return 10 + (c - 'a');
    }
    if (c >= 'A' && c <= 'F') {
        return 10 + (c - 'A');
    }
    return -1;
}

static const char *find_sha256sum_bin(const char *override_path) {
    static const char *const candidates[] = {
        "/bin/sha256sum",
        "/usr/bin/sha256sum",
        "/sbin/sha256sum",
        NULL
    };
    size_t i;

    if (override_path != NULL && override_path[0] != '\0') {
        return (access(override_path, X_OK) == 0) ? override_path : NULL;
    }
    for (i = 0; candidates[i] != NULL; i++) {
        if (access(candidates[i], X_OK) == 0) {
            return candidates[i];
        }
    }
    return NULL;
}

/*
 * Computes SHA-256 of file_path by fork+execv of a fixed sha256sum binary
 * (no shell, fixed argv). Output must begin with 64 hex chars.
 */
static int compute_file_sha256(const char *sha_bin, const char *file_path,
                               uint8_t out_digest[SHA256_BYTES]) {
    int pipefd[2];
    pid_t pid;
    char buf[160];
    size_t got = 0;
    int status = 0;
    size_t i;

    if (sha_bin == NULL) {
        return -ENOENT;
    }
    if (pipe(pipefd) != 0) {
        return -errno;
    }
    pid = fork();
    if (pid < 0) {
        int e = errno;
        (void)close(pipefd[0]);
        (void)close(pipefd[1]);
        return -e;
    }
    if (pid == 0) {
        char *const argv[] = {
            (char *)sha_bin,
            (char *)file_path,
            NULL
        };
        int devnull = open("/dev/null", O_WRONLY);
        (void)close(pipefd[0]);
        if (dup2(pipefd[1], STDOUT_FILENO) < 0) {
            _exit(127);
        }
        if (devnull >= 0) {
            (void)dup2(devnull, STDERR_FILENO);
            if (devnull != STDERR_FILENO) {
                (void)close(devnull);
            }
        }
        (void)close(pipefd[1]);
        execv(sha_bin, argv);
        _exit(127);
    }

    (void)close(pipefd[1]);
    while (got < sizeof(buf) - 1) {
        ssize_t n = read(pipefd[0], buf + got, sizeof(buf) - 1 - got);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        if (n == 0) {
            break;
        }
        got += (size_t)n;
    }
    buf[got] = '\0';
    (void)close(pipefd[0]);

    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            return -ECHILD;
        }
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0 || got < 64) {
        return -EIO;
    }
    for (i = 0; i < SHA256_BYTES; i++) {
        int hi = hex_val(buf[i * 2]);
        int lo = hex_val(buf[i * 2 + 1]);
        if (hi < 0 || lo < 0) {
            return -EIO;
        }
        out_digest[i] = (uint8_t)((hi << 4) | lo);
    }
    return 0;
}

static int parse_stage(const char *s, uint8_t *out_id) {
    if (strcmp(s, "1K") == 0) {
        *out_id = STAGE_1K;
        return 0;
    }
    if (strcmp(s, "1M") == 0) {
        *out_id = STAGE_1M;
        return 0;
    }
    if (strcmp(s, "16M") == 0) {
        *out_id = STAGE_16M;
        return 0;
    }
    if (strcmp(s, "ROOTFS") == 0) {
        *out_id = STAGE_ROOTFS;
        return 0;
    }
    if (strcmp(s, "PROVISION") == 0) {
        *out_id = STAGE_PROVISION;
        return 0;
    }
    return -1;
}

static uint64_t stage_expected_limit(uint8_t stage_id, uint64_t max_bytes) {
    switch (stage_id) {
        case STAGE_1K:        return (max_bytes < 1024u) ? max_bytes : 1024u;
        case STAGE_1M:        return (max_bytes < 1048576u) ? max_bytes : 1048576u;
        case STAGE_16M:       return (max_bytes < 16777216u) ? max_bytes : 16777216u;
        case STAGE_ROOTFS:    return max_bytes;
        case STAGE_PROVISION: return (max_bytes < 512u) ? max_bytes : 512u;
        default:              return 0;
    }
}

static int configure_raw_tty(int fd) {
    struct termios tio;
    if (!isatty(fd)) {
        return 0;
    }
    if (tcgetattr(fd, &tio) != 0) {
        return -errno;
    }
    /* Equivalent to cfmakeraw(), written purely in POSIX C99. */
    tio.c_iflag &= (tcflag_t)~(IGNBRK | BRKINT | PARMRK | ISTRIP | INLCR | IGNCR | ICRNL | IXON);
    tio.c_oflag &= (tcflag_t)~OPOST;
    tio.c_lflag &= (tcflag_t)~(ECHO | ECHONL | ICANON | ISIG | IEXTEN);
    tio.c_cflag &= (tcflag_t)~(CSIZE | PARENB);
    tio.c_cflag |= (tcflag_t)(CS8 | CREAD | CLOCAL);
    tio.c_cc[VMIN] = 0;
    tio.c_cc[VTIME] = 0;
    (void)cfsetispeed(&tio, B115200);
    (void)cfsetospeed(&tio, B115200);
    if (tcsetattr(fd, TCSANOW, &tio) != 0) {
        return -errno;
    }
    (void)tcflush(fd, TCIOFLUSH);
    return 0;
}

static int write_output_all(int out_fd, const uint8_t *buf, size_t len) {
    size_t done = 0;
    while (done < len) {
        ssize_t n = write(out_fd, buf + done, len - done);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -errno;
        }
        done += (size_t)n;
    }
    return 0;
}

static int parse_u64(const char *s, uint64_t *out) {
    char *end = NULL;
    unsigned long long val;
    if (s == NULL || s[0] == '\0' || s[0] == '-') {
        return -1;
    }
    errno = 0;
    val = strtoull(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0') {
        return -1;
    }
    *out = (uint64_t)val;
    return 0;
}

static void print_usage(const char *argv0) {
    fprintf(stderr,
            "Usage: %s (--device PATH | --stdio) --out PATH --max-bytes N "
            "--stage (1K|1M|16M|ROOTFS|PROVISION) [--status-file PATH] [--timeout-ms N] "
            "[--sha256sum PATH]\n",
            argv0);
}

int main(int argc, char **argv) {
    const char *device_path = NULL;
    const char *out_path = NULL;
    const char *status_path = NULL;
    const char *stage_str = NULL;
    const char *sha_override = NULL;
    int use_stdio = 0;
    uint64_t max_bytes = 0;
    uint64_t timeout_ms_u64 = 120000u;
    uint32_t timeout_ms;
    uint8_t want_stage = 0;
    int rfd = -1;
    int wfd = -1;
    int out_fd = -1;
    int own_tty = 0;
    const char *sha_bin = NULL;
    uint8_t payload[CDFT_MAX_CHUNK];
    uint8_t opcode = 0;
    uint32_t seq = 0;
    uint16_t plen = 0;
    uint32_t err_status = ST_OK;
    uint32_t chunk_size = 0;
    uint64_t total_bytes = 0;
    uint8_t expected_sha[SHA256_BYTES];
    uint8_t actual_sha[SHA256_BYTES];
    uint64_t received = 0;
    uint32_t expected_seq = 0;
    uint32_t crc_retries = 0;
    uint64_t stage_cap;
    int i;
    int rc;
    int exit_code = 1;

    (void)signal(SIGPIPE, SIG_IGN);

    for (i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--stdio") == 0) {
            use_stdio = 1;
        } else if (strcmp(argv[i], "--device") == 0 && i + 1 < argc) {
            device_path = argv[++i];
        } else if (strcmp(argv[i], "--out") == 0 && i + 1 < argc) {
            out_path = argv[++i];
        } else if (strcmp(argv[i], "--max-bytes") == 0 && i + 1 < argc) {
            if (parse_u64(argv[++i], &max_bytes) != 0) {
                fprintf(stderr, "Invalid --max-bytes\n");
                return 2;
            }
        } else if (strcmp(argv[i], "--stage") == 0 && i + 1 < argc) {
            stage_str = argv[++i];
        } else if (strcmp(argv[i], "--status-file") == 0 && i + 1 < argc) {
            status_path = argv[++i];
        } else if (strcmp(argv[i], "--timeout-ms") == 0 && i + 1 < argc) {
            if (parse_u64(argv[++i], &timeout_ms_u64) != 0 || timeout_ms_u64 < 500u || timeout_ms_u64 > 600000u) {
                fprintf(stderr, "Invalid --timeout-ms (500..600000)\n");
                return 2;
            }
        } else if (strcmp(argv[i], "--sha256sum") == 0 && i + 1 < argc) {
            sha_override = argv[++i];
        } else {
            print_usage(argv[0]);
            return 2;
        }
    }

    if ((use_stdio && device_path != NULL) || (!use_stdio && device_path == NULL) ||
        out_path == NULL || max_bytes == 0 || stage_str == NULL) {
        print_usage(argv[0]);
        return 2;
    }
    if (parse_stage(stage_str, &want_stage) != 0) {
        fprintf(stderr, "Invalid --stage: %s\n", stage_str);
        return 2;
    }
    timeout_ms = (uint32_t)timeout_ms_u64;
    stage_cap = stage_expected_limit(want_stage, max_bytes);

    sha_bin = find_sha256sum_bin(sha_override);
    if (sha_bin == NULL) {
        write_status_file(status_path, "FAILED", stage_str, 0, 0, 0, "sha256sum_missing");
        fprintf(stderr, "sha256sum binary not found\n");
        return 3;
    }

    if (use_stdio) {
        rfd = STDIN_FILENO;
        wfd = STDOUT_FILENO;
    } else {
        rfd = open(device_path, O_RDWR | O_NOCTTY);
        if (rfd < 0) {
            write_status_file(status_path, "FAILED", stage_str, 0, 0, 0, "open_device_failed");
            fprintf(stderr, "open(%s) failed: %s\n", device_path, strerror(errno));
            return 4;
        }
        own_tty = 1;
        rc = configure_raw_tty(rfd);
        if (rc != 0) {
            write_status_file(status_path, "FAILED", stage_str, 0, 0, 0, "termios_failed");
            fprintf(stderr, "configure_raw_tty failed: %d\n", rc);
            goto cleanup;
        }
        wfd = rfd;
    }

    write_status_file(status_path, "WAIT_HELLO", stage_str, 0, 0, 0, "listening");

    /* 1. Receive HELLO */
    rc = recv_frame(rfd, &opcode, &seq, payload, &plen, timeout_ms, &err_status);
    if (rc != 0) {
        write_status_file(status_path, "FAILED", stage_str, 0, 0, 0, "hello_recv_failed");
        (void)send_ready(wfd, 0, err_status, CDFT_MAX_CHUNK, stage_cap, 3000u);
        goto cleanup;
    }
    if (opcode != OP_HELLO || plen != HELLO_PAYLOAD_SIZE) {
        write_status_file(status_path, "FAILED", stage_str, 0, 0, 0, "bad_hello_frame");
        (void)send_ready(wfd, seq, ST_BAD_LEN, CDFT_MAX_CHUNK, stage_cap, 3000u);
        goto cleanup;
    }
    if (payload[0] != want_stage) {
        write_status_file(status_path, "FAILED", stage_str, 0, 0, 0, "stage_mismatch");
        (void)send_ready(wfd, seq, ST_BAD_STAGE, CDFT_MAX_CHUNK, stage_cap, 3000u);
        goto cleanup;
    }

    hello_expect_provision = (payload[1] & HELLO_FLAG_EXPECT_PROVISION) ? 1 : 0;
    chunk_size = get_le32(payload + 4);
    total_bytes = get_le64(payload + 8);
    memcpy(expected_sha, payload + 16, SHA256_BYTES);

    if (chunk_size == 0 || chunk_size > CDFT_MAX_CHUNK) {
        write_status_file(status_path, "FAILED", stage_str, 0, total_bytes, 0, "bad_chunk_size");
        (void)send_ready(wfd, seq, ST_BAD_LEN, CDFT_MAX_CHUNK, stage_cap, 3000u);
        goto cleanup;
    }
    if (total_bytes == 0 || total_bytes > stage_cap) {
        write_status_file(status_path, "FAILED", stage_str, 0, total_bytes, 0, "payload_too_large");
        (void)send_ready(wfd, seq, ST_TOO_LARGE, CDFT_MAX_CHUNK, stage_cap, 3000u);
        goto cleanup;
    }
    if ((want_stage == STAGE_1K && total_bytes != 1024u) ||
        (want_stage == STAGE_1M && total_bytes != 1048576u) ||
        (want_stage == STAGE_16M && total_bytes != 16777216u)) {
        write_status_file(status_path, "FAILED", stage_str, 0, total_bytes, 0, "stage_size_mismatch");
        (void)send_ready(wfd, seq, ST_SIZE_MISMATCH, CDFT_MAX_CHUNK, stage_cap, 3000u);
        goto cleanup;
    }

    out_fd = open(out_path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (out_fd < 0) {
        write_status_file(status_path, "FAILED", stage_str, 0, total_bytes, 0, "open_out_failed");
        (void)send_ready(wfd, seq, ST_IO_ERROR, CDFT_MAX_CHUNK, stage_cap, 3000u);
        goto cleanup;
    }

    if (send_ready(wfd, seq, ST_OK, chunk_size, stage_cap, 5000u) != 0) {
        write_status_file(status_path, "FAILED", stage_str, 0, total_bytes, 0, "send_ready_failed");
        goto cleanup_unlink;
    }

    write_status_file(status_path, "RECEIVING", stage_str, 0, total_bytes, 0, "in_progress");

    /* 2. Receive DATA frames until FINISH or ABORT */
    for (;;) {
        rc = recv_frame(rfd, &opcode, &seq, payload, &plen, timeout_ms, &err_status);
        if (rc != 0) {
            if (err_status == ST_BAD_CRC) {
                crc_retries++;
                if (crc_retries > 32u) {
                    write_status_file(status_path, "FAILED", stage_str, received, total_bytes, crc_retries, "crc_retry_exhausted");
                    (void)send_ack(wfd, expected_seq, ST_BAD_CRC, received, 3000u);
                    goto cleanup_unlink;
                }
                write_status_file(status_path, "RECEIVING", stage_str, received, total_bytes, crc_retries, "crc_retry");
                if (send_ack(wfd, expected_seq, ST_BAD_CRC, received, 5000u) != 0) {
                    goto cleanup_unlink;
                }
                continue;
            }
            write_status_file(status_path, "FAILED", stage_str, received, total_bytes, crc_retries,
                              (err_status == ST_TIMEOUT) ? "recv_timeout" : "recv_io_error");
            goto cleanup_unlink;
        }

        if (opcode == OP_ABORT) {
            write_status_file(status_path, "FAILED", stage_str, received, total_bytes, crc_retries, "host_aborted");
            (void)send_ack(wfd, seq, ST_ABORTED, received, 3000u);
            goto cleanup_unlink;
        }

        if (opcode == OP_DATA) {
            if (plen == 0 || plen > chunk_size) {
                write_status_file(status_path, "FAILED", stage_str, received, total_bytes, crc_retries, "bad_data_len");
                (void)send_ack(wfd, seq, ST_BAD_LEN, received, 3000u);
                goto cleanup_unlink;
            }
            /* Idempotent retransmission handling when host missed prior ACK. */
            if (expected_seq > 0 && seq == expected_seq - 1u) {
                if (send_ack(wfd, seq, ST_OK, received, 5000u) != 0) {
                    goto cleanup_unlink;
                }
                continue;
            }
            if (seq != expected_seq) {
                write_status_file(status_path, "FAILED", stage_str, received, total_bytes, crc_retries, "bad_seq");
                (void)send_ack(wfd, expected_seq, ST_BAD_SEQ, received, 3000u);
                goto cleanup_unlink;
            }
            if (received + (uint64_t)plen > total_bytes) {
                write_status_file(status_path, "FAILED", stage_str, received, total_bytes, crc_retries, "overflow");
                (void)send_ack(wfd, seq, ST_TOO_LARGE, received, 3000u);
                goto cleanup_unlink;
            }
            if (write_output_all(out_fd, payload, plen) != 0) {
                write_status_file(status_path, "FAILED", stage_str, received, total_bytes, crc_retries, "write_out_failed");
                (void)send_ack(wfd, seq, ST_IO_ERROR, received, 3000u);
                goto cleanup_unlink;
            }
            received += (uint64_t)plen;
            expected_seq++;
            if (received == total_bytes || (expected_seq % 32u) == 0u) {
                write_status_file(status_path, "RECEIVING", stage_str, received, total_bytes, crc_retries, "in_progress");
            }
            if (send_ack(wfd, seq, ST_OK, received, 5000u) != 0) {
                write_status_file(status_path, "FAILED", stage_str, received, total_bytes, crc_retries, "send_ack_failed");
                goto cleanup_unlink;
            }
            continue;
        }

        if (opcode == OP_FINISH) {
            if (plen != 0) {
                write_status_file(status_path, "FAILED", stage_str, received, total_bytes, crc_retries, "bad_finish_len");
                (void)send_verify(wfd, seq, ST_BAD_LEN, received, NULL, 3000u);
                goto cleanup_unlink;
            }
            break;
        }

        write_status_file(status_path, "FAILED", stage_str, received, total_bytes, crc_retries, "unexpected_opcode");
        (void)send_ack(wfd, seq, ST_BAD_MAGIC_OR_VER, received, 3000u);
        goto cleanup_unlink;
    }

    (void)close(out_fd);
    out_fd = -1;

    /* 3. Exact byte-count verification */
    if (received != total_bytes) {
        write_status_file(status_path, "FAILED", stage_str, received, total_bytes, crc_retries, "size_mismatch");
        (void)send_verify(wfd, seq, ST_SIZE_MISMATCH, received, NULL, 5000u);
        goto cleanup_unlink;
    }

    /* 4. Cryptographic SHA-256 verification */
    write_status_file(status_path, "VERIFYING", stage_str, received, total_bytes, crc_retries, "sha256");
    memset(actual_sha, 0, sizeof(actual_sha));
    if (compute_file_sha256(sha_bin, out_path, actual_sha) != 0) {
        write_status_file(status_path, "FAILED", stage_str, received, total_bytes, crc_retries, "sha256_exec_failed");
        (void)send_verify(wfd, seq, ST_IO_ERROR, received, NULL, 5000u);
        goto cleanup_unlink;
    }
    if (memcmp(actual_sha, expected_sha, SHA256_BYTES) != 0) {
        write_status_file(status_path, "FAILED", stage_str, received, total_bytes, crc_retries, "sha256_mismatch");
        (void)send_verify(wfd, seq, ST_SHA256_MISMATCH, received, actual_sha, 5000u);
        goto cleanup_unlink;
    }

    write_status_file(status_path, "PASS", stage_str, received, total_bytes, crc_retries, "verified");
    if (send_verify(wfd, seq, ST_OK, received, actual_sha, 5000u) != 0) {
        exit_code = 5;
        goto cleanup;
    }
    exit_code = 0;
    goto cleanup;

cleanup_unlink:
    if (out_fd >= 0) {
        (void)close(out_fd);
        out_fd = -1;
    }
    (void)unlink(out_path);

cleanup:
    if (out_fd >= 0) {
        (void)close(out_fd);
    }
    if (own_tty && rfd >= 0) {
        (void)close(rfd);
    }
    return exit_code;
}
