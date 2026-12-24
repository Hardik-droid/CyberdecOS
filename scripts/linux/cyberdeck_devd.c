/*
 * cyberdeck_devd.c — Authenticated, bounded USB CDC-ACM maintenance daemon
 * for CyberDeck OS Phase 14C.1 (development mode ONLY).
 *
 * Protocol: CDDV v1 (16-byte LE header + payload + IEEE CRC-32 + HMAC-SHA256).
 * Security contract:
 *   - Pure C99, static-linkable, -D_FORTIFY_SOURCE=3 -Wall -Wextra -Werror.
 *   - Built-in FIPS 180-4 SHA-256 + RFC 2104 HMAC-SHA256 (zero external libs).
 *   - Refuses to start if dev key file (/run/cyberdeck-dev/dev.key) is missing,
 *     insecure (group/world readable), symlinked, or shorter than 32 bytes.
 *   - Refuses to start if /etc/cyberdeck-production exists (disabled in prod).
 *   - Challenge-response authentication: every request must carry HMAC-SHA256
 *     over (session_nonce || op || seq || payload_len || payload).
 *   - ZERO arbitrary shell execution! Fixed allowlisted operations only:
 *       0x01 HELLO    -> returns 32-byte random session nonce + protocol info
 *       0x02 STATUS   -> uptime, build_id, meminfo, USB state, dev mode info
 *       0x03 HEALTH   -> compact key=value health report
 *       0x04 LOGS     -> bounded tail (<= 32 KiB) of /run/cyberdeck-diag/latest.txt
 *       0x05 DIAGNOSE -> triggers fixed /usr/local/bin/cyberdeck-diag-collect (no args)
 *       0x06 EXEC_RO  -> fixed read-only argv allowlist (whoami, uname, free, uptime, ls)
 *       0x07 RESTART  -> systemctl restart of strictly allowlisted unit ONLY
 *       0x08 DEPLOY_B -> begin staged atomic RAM deploy of allowlisted target
 *       0x09 DEPLOY_D -> append chunk to staging file (bounded <= 32 MiB)
 *       0x0A DEPLOY_C -> verify SHA-256 + ELF64 AArch64, save 1 rolling rollback,
 *                        atomic rename into RAM fs, restart affected service,
 *                        auto-rollback if restart/health fails!
 *       0x0B ROLLBACK -> restore single rolling rollback generation atomically
 *       0x0C LISTAPPS -> read-only listing of installed app binaries
 *   - Zero writes to internal eMMC (/dev/mmcblk0*). Only RAM paths allowed.
 *   - Zero credential logging; scrubs key/secret buffers on exit.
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
#include <sys/random.h>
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

#define CDDV_MAGIC         0x56444443u /* "CDDV" LE */
#define CDDV_VERSION       1u
#define CDDV_HDR_SIZE      16u
#define CDDV_TAG_SIZE      32u
#define CDDV_MAX_PAYLOAD   4096u
#define CDDV_MAX_RESP      32768u
#define CDDV_MAX_DEPLOY    (32u * 1024u * 1024u)
#define CDDV_KEY_MIN       32u
#define CDDV_KEY_MAX       256u

#define OP_HELLO           0x01u
#define OP_STATUS          0x02u
#define OP_HEALTH          0x03u
#define OP_LOGS            0x04u
#define OP_DIAGNOSE        0x05u
#define OP_EXEC_RO         0x06u
#define OP_RESTART         0x07u
#define OP_DEPLOY_BEGIN    0x08u
#define OP_DEPLOY_DATA     0x09u
#define OP_DEPLOY_COMMIT   0x0Au
#define OP_ROLLBACK        0x0Bu
#define OP_LISTAPPS        0x0Cu

#define ST_OK              0u
#define ST_BAD_HDR         1u
#define ST_BAD_CRC         2u
#define ST_AUTH_FAIL       3u
#define ST_FORBIDDEN       4u
#define ST_TOO_LARGE       5u
#define ST_IO_ERR          6u
#define ST_BAD_ARG         7u
#define ST_VERIFY_FAIL     8u
#define ST_ROLLED_BACK     9u

#define PROD_MARKER        "/etc/cyberdeck-production"
#define ROLLBACK_DIR       "/run/cyberdeck-rollback"
#define STAGE_DIR          "/run/cyberdeck-deploy"
#define DIAG_COLLECT_BIN   "/usr/local/bin/cyberdeck-diag-collect"
#define DIAG_LATEST_LOG    "/run/cyberdeck-diag/latest.txt"

static void secure_zero(void *p, size_t n) {
    volatile unsigned char *b = (volatile unsigned char *)p;
    while (n-- > 0) {
        *b++ = 0;
    }
}

/* ---------- Pure C99 FIPS 180-4 SHA-256 + RFC 2104 HMAC-SHA256 ---------- */

typedef struct {
    uint32_t state[8];
    uint64_t count;
    uint8_t buf[64];
} sha256_ctx_t;

static const uint32_t SHA256_K[64] = {
    0x428a2f98u,0x71374491u,0xb5c0fbcfu,0xe9b5dba5u,0x3956c25bu,0x59f111f1u,0x923f82a4u,0xab1c5ed5u,
    0xd807aa98u,0x12835b01u,0x243185beu,0x550c7dc3u,0x72be5d74u,0x80deb1feu,0x9bdc06a7u,0xc19bf174u,
    0xe49b69c1u,0xefbe4786u,0x0fc19dc6u,0x240ca1ccu,0x2de92c6fu,0x4a7484aau,0x5cb0a9dcu,0x76f988dau,
    0x983e5152u,0xa831c66du,0xb00327c8u,0xbf597fc7u,0xc6e00bf3u,0xd5a79147u,0x06ca6351u,0x14292967u,
    0x27b70a85u,0x2e1b2138u,0x4d2c6dfcu,0x53380d13u,0x650a7354u,0x766a0abbu,0x81c2c92eu,0x92722c85u,
    0xa2bfe8a1u,0xa81a664bu,0xc24b8b70u,0xc76c51a3u,0xd192e819u,0xd6990624u,0xf40e3585u,0x106aa070u,
    0x19a4c116u,0x1e376c08u,0x2748774cu,0x34b0bcb5u,0x391c0cb3u,0x4ed8aa4au,0x5b9cca4fu,0x682e6ff3u,
    0x748f82eeu,0x78a5636fu,0x84c87814u,0x8cc70208u,0x90befffau,0xa4506cebu,0xbef9a3f7u,0xc67178f2u
};

static uint32_t rotr32(uint32_t x, uint32_t n) { return (x >> n) | (x << (32u - n)); }

static void sha256_transform(uint32_t st[8], const uint8_t blk[64]) {
    uint32_t w[64], a, b, c, d, e, f, g, h, t1, t2;
    int i;
    for (i = 0; i < 16; i++) {
        w[i] = ((uint32_t)blk[i*4] << 24) | ((uint32_t)blk[i*4+1] << 16)
             | ((uint32_t)blk[i*4+2] << 8) | (uint32_t)blk[i*4+3];
    }
    for (i = 16; i < 64; i++) {
        uint32_t s0 = rotr32(w[i-15], 7) ^ rotr32(w[i-15], 18) ^ (w[i-15] >> 3);
        uint32_t s1 = rotr32(w[i-2], 17) ^ rotr32(w[i-2], 19) ^ (w[i-2] >> 10);
        w[i] = w[i-16] + s0 + w[i-7] + s1;
    }
    a=st[0]; b=st[1]; c=st[2]; d=st[3]; e=st[4]; f=st[5]; g=st[6]; h=st[7];
    for (i = 0; i < 64; i++) {
        uint32_t S1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        t1 = h + S1 + ch + SHA256_K[i] + w[i];
        uint32_t S0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        t2 = S0 + maj;
        h=g; g=f; f=e; e=d+t1; d=c; c=b; b=a; a=t1+t2;
    }
    st[0]+=a; st[1]+=b; st[2]+=c; st[3]+=d; st[4]+=e; st[5]+=f; st[6]+=g; st[7]+=h;
}

static void sha256_init(sha256_ctx_t *ctx) {
    ctx->state[0]=0x6a09e667u; ctx->state[1]=0xbb67ae85u; ctx->state[2]=0x3c6ef372u; ctx->state[3]=0xa54ff53au;
    ctx->state[4]=0x510e527fu; ctx->state[5]=0x9b05688cu; ctx->state[6]=0x1f83d9abu; ctx->state[7]=0x5be0cd19u;
    ctx->count = 0;
}

static void sha256_update(sha256_ctx_t *ctx, const uint8_t *data, size_t len) {
    size_t idx = (size_t)(ctx->count & 63u);
    ctx->count += len;
    while (len > 0) {
        size_t take = 64u - idx;
        if (take > len) { take = len; }
        memcpy(ctx->buf + idx, data, take);
        data += take;
        len -= take;
        idx += take;
        if (idx == 64u) {
            sha256_transform(ctx->state, ctx->buf);
            idx = 0;
        }
    }
}

static void sha256_final(sha256_ctx_t *ctx, uint8_t out[32]) {
    uint8_t pad[64];
    uint8_t len_be[8];
    uint64_t bits = ctx->count * 8u;
    size_t idx = (size_t)(ctx->count & 63u);
    size_t pad_len = (idx < 56u) ? (56u - idx) : (120u - idx);
    int i;
    memset(pad, 0, sizeof(pad));
    pad[0] = 0x80u;
    sha256_update(ctx, pad, pad_len);
    for (i = 0; i < 8; i++) {
        len_be[i] = (uint8_t)((bits >> (56 - i*8)) & 0xFFu);
    }
    sha256_update(ctx, len_be, 8);
    for (i = 0; i < 8; i++) {
        out[i*4]   = (uint8_t)((ctx->state[i] >> 24) & 0xFFu);
        out[i*4+1] = (uint8_t)((ctx->state[i] >> 16) & 0xFFu);
        out[i*4+2] = (uint8_t)((ctx->state[i] >> 8) & 0xFFu);
        out[i*4+3] = (uint8_t)(ctx->state[i] & 0xFFu);
    }
    secure_zero(ctx, sizeof(*ctx));
}

static void hmac_sha256(const uint8_t *key, size_t klen,
                        const uint8_t *m1, size_t l1,
                        const uint8_t *m2, size_t l2,
                        uint8_t out[32]) {
    uint8_t kblk[64], ipad[64], opad[64], inner[32];
    sha256_ctx_t ctx;
    size_t i;
    memset(kblk, 0, sizeof(kblk));
    if (klen > 64u) {
        sha256_init(&ctx);
        sha256_update(&ctx, key, klen);
        sha256_final(&ctx, kblk);
    } else {
        memcpy(kblk, key, klen);
    }
    for (i = 0; i < 64u; i++) {
        ipad[i] = (uint8_t)(kblk[i] ^ 0x36u);
        opad[i] = (uint8_t)(kblk[i] ^ 0x5cu);
    }
    sha256_init(&ctx);
    sha256_update(&ctx, ipad, 64u);
    if (l1 > 0 && m1 != NULL) { sha256_update(&ctx, m1, l1); }
    if (l2 > 0 && m2 != NULL) { sha256_update(&ctx, m2, l2); }
    sha256_final(&ctx, inner);

    sha256_init(&ctx);
    sha256_update(&ctx, opad, 64u);
    sha256_update(&ctx, inner, 32u);
    sha256_final(&ctx, out);
    secure_zero(kblk, sizeof(kblk));
    secure_zero(ipad, sizeof(ipad));
    secure_zero(opad, sizeof(opad));
    secure_zero(inner, sizeof(inner));
}

static int ct_memeq(const uint8_t *a, const uint8_t *b, size_t n) {
    uint8_t diff = 0;
    size_t i;
    for (i = 0; i < n; i++) { diff |= (uint8_t)(a[i] ^ b[i]); }
    return diff == 0;
}

/* ---------- CRC-32 & little-endian helpers ---------- */

static uint32_t crc_tab[256];
static int crc_init_done = 0;

static uint32_t calc_crc32(const uint8_t *a, size_t la, const uint8_t *b, size_t lb) {
    uint32_t c = 0xFFFFFFFFu;
    size_t i, j;
    if (!crc_init_done) {
        for (i = 0; i < 256u; i++) {
            uint32_t v = (uint32_t)i;
            for (j = 0; j < 8u; j++) { v = (v & 1u) ? (0xEDB88320u ^ (v >> 1)) : (v >> 1); }
            crc_tab[i] = v;
        }
        crc_init_done = 1;
    }
    for (i = 0; i < la; i++) { c = crc_tab[(c ^ a[i]) & 0xFFu] ^ (c >> 8); }
    for (i = 0; i < lb; i++) { c = crc_tab[(c ^ b[i]) & 0xFFu] ^ (c >> 8); }
    return c ^ 0xFFFFFFFFu;
}

static uint16_t get_le16(const uint8_t *p) { return (uint16_t)p[0] | ((uint16_t)p[1] << 8); }
static uint32_t get_le32(const uint8_t *p) { return (uint32_t)p[0] | ((uint32_t)p[1]<<8) | ((uint32_t)p[2]<<16) | ((uint32_t)p[3]<<24); }
static void put_le16(uint8_t *p, uint16_t v) { p[0]=(uint8_t)v; p[1]=(uint8_t)(v>>8); }
static void put_le32(uint8_t *p, uint32_t v) { p[0]=(uint8_t)v; p[1]=(uint8_t)(v>>8); p[2]=(uint8_t)(v>>16); p[3]=(uint8_t)(v>>24); }

static int write_all(int fd, const uint8_t *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t w = write(fd, buf + sent, len - sent);
        if (w < 0) {
            if (errno == EINTR || errno == EAGAIN) { continue; }
            return -errno;
        }
        if (w == 0) { return -EPIPE; }
        sent += (size_t)w;
    }
    return 0;
}

static int read_exact(int fd, uint8_t *buf, size_t len, uint32_t timeout_ms) {
    size_t got = 0;
    struct timespec start, now;
    (void)clock_gettime(CLOCK_MONOTONIC, &start);
    while (got < len) {
        fd_set rfds;
        struct timeval tv;
        long elapsed_ms;
        long rem_ms;
        int rc;
        (void)clock_gettime(CLOCK_MONOTONIC, &now);
        elapsed_ms = (long)(now.tv_sec - start.tv_sec)*1000L + (long)(now.tv_nsec - start.tv_nsec)/1000000L;
        rem_ms = (long)timeout_ms - elapsed_ms;
        if (rem_ms <= 0) { return -ETIMEDOUT; }
        FD_ZERO(&rfds);
        FD_SET(fd, &rfds);
        tv.tv_sec = rem_ms / 1000L;
        tv.tv_usec = (suseconds_t)((rem_ms % 1000L) * 1000L);
        rc = select(fd + 1, &rfds, NULL, NULL, &tv);
        if (rc < 0) { if (errno == EINTR) { continue; } return -errno; }
        if (rc == 0) { return -ETIMEDOUT; }
        {
            ssize_t r = read(fd, buf + got, len - got);
            if (r < 0) { if (errno == EINTR || errno == EAGAIN) { continue; } return -errno; }
            if (r == 0) { return -EPIPE; }
            got += (size_t)r;
        }
    }
    return 0;
}

static int send_resp(int wfd, uint8_t op, uint32_t seq, uint32_t status,
                     const uint8_t *body, uint16_t len) {
    uint8_t hdr[CDDV_HDR_SIZE];
    uint8_t st4[4];
    uint16_t total_len = (uint16_t)(4u + len);
    put_le32(hdr, CDDV_MAGIC);
    hdr[4] = CDDV_VERSION;
    hdr[5] = (uint8_t)(op | 0x80u);
    put_le16(hdr + 6, total_len);
    put_le32(hdr + 8, seq);
    put_le32(st4, status);
    {
        if (len > 0 && body != NULL) {
            uint8_t *comb = (uint8_t *)malloc(4u + len);
            uint32_t crc;
            if (comb == NULL) { return -ENOMEM; }
            memcpy(comb, st4, 4);
            memcpy(comb + 4, body, len);
            crc = calc_crc32(hdr, 12, comb, 4u + len);
            put_le32(hdr + 12, crc);
            if (write_all(wfd, hdr, sizeof(hdr)) != 0 || write_all(wfd, comb, 4u + len) != 0) {
                free(comb);
                return -EIO;
            }
            free(comb);
            return 0;
        }
        put_le32(hdr + 12, calc_crc32(hdr, 12, st4, 4));
    }
    if (write_all(wfd, hdr, sizeof(hdr)) != 0) { return -EIO; }
    return write_all(wfd, st4, 4);
}

/* ---------- Allowlists ---------- */

static const char *allowed_deploy_target(const char *id, int *is_elf) {
    if (strcmp(id, "cyberdeck-shell") == 0)     { *is_elf = 1; return "/usr/bin/cyberdeck-shell"; }
    if (strcmp(id, "cyberdeck-firstboot") == 0) { *is_elf = 1; return "/usr/bin/cyberdeck-firstboot"; }
    if (strcmp(id, "cyberdeckd") == 0)          { *is_elf = 1; return "/usr/bin/cyberdeckd"; }
    if (strcmp(id, "cyberdeckctl") == 0)        { *is_elf = 1; return "/usr/bin/cyberdeckctl"; }
    if (strcmp(id, "cyberdeck-device.conf") == 0) { *is_elf = 0; return "/etc/cyberdeck-device.conf"; }
    return NULL;
}

static const char *allowed_restart_unit(const char *unit) {
    if (strcmp(unit, "cyberdeck-daemon.service") == 0)            { return "cyberdeck-daemon.service"; }
    if (strcmp(unit, "cyberdeck-desktop-autostart.service") == 0) { return "cyberdeck-desktop-autostart.service"; }
    return NULL;
}

static int verify_elf64_aarch64(const char *path) {
    uint8_t ehdr[20];
    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    ssize_t r;
    if (fd < 0) { return 0; }
    r = read(fd, ehdr, sizeof(ehdr));
    (void)close(fd);
    if (r != (ssize_t)sizeof(ehdr)) { return 0; }
    return ehdr[0] == 0x7Fu && ehdr[1] == 'E' && ehdr[2] == 'L' && ehdr[3] == 'F'
        && ehdr[4] == 2u /* ELFCLASS64 */ && ehdr[5] == 1u /* ELFDATA2LSB */
        && ehdr[18] == 0xB7u && ehdr[19] == 0x00u /* EM_AARCH64 */;
}

static int sha256_file_hex(const char *path, char out_hex[65]) {
    sha256_ctx_t ctx;
    uint8_t buf[4096], dig[32];
    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    ssize_t r;
    size_t i;
    static const char hex[] = "0123456789abcdef";
    if (fd < 0) { return -errno; }
    sha256_init(&ctx);
    while ((r = read(fd, buf, sizeof(buf))) > 0) {
        sha256_update(&ctx, buf, (size_t)r);
    }
    (void)close(fd);
    if (r < 0) { return -EIO; }
    sha256_final(&ctx, dig);
    for (i = 0; i < 32u; i++) {
        out_hex[i*2] = hex[(dig[i] >> 4) & 0xFu];
        out_hex[i*2 + 1] = hex[dig[i] & 0xFu];
    }
    out_hex[64] = '\0';
    return 0;
}

static int run_fixed_capture(char *const argv[], char *out, size_t cap, int *exit_code) {
    int pfd[2];
    pid_t pid;
    size_t got = 0;
    int status = 0;
    if (pipe(pfd) != 0) { return -errno; }
    pid = fork();
    if (pid < 0) { (void)close(pfd[0]); (void)close(pfd[1]); return -errno; }
    if (pid == 0) {
        (void)close(pfd[0]);
        if (dup2(pfd[1], STDOUT_FILENO) < 0 || dup2(pfd[1], STDERR_FILENO) < 0) { _exit(127); }
        (void)close(pfd[1]);
        execv(argv[0], argv);
        _exit(127);
    }
    (void)close(pfd[1]);
    while (got + 1u < cap) {
        ssize_t r = read(pfd[0], out + got, cap - 1u - got);
        if (r < 0) { if (errno == EINTR) { continue; } break; }
        if (r == 0) { break; }
        got += (size_t)r;
    }
    out[got] = '\0';
    (void)close(pfd[0]);
    while (waitpid(pid, &status, 0) < 0) { if (errno != EINTR) { return -ECHILD; } }
    *exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : 128;
    return (int)got;
}

static int read_file_bounded(const char *path, char *out, size_t cap) {
    int fd = open(path, O_RDONLY);
    size_t got = 0;
    ssize_t r;
    if (fd < 0) { return -errno; }
    while (got + 1u < cap) {
        r = read(fd, out + got, cap - 1u - got);
        if (r < 0) { if (errno == EINTR) { continue; } (void)close(fd); return -EIO; }
        if (r == 0) { break; }
        got += (size_t)r;
    }
    out[got] = '\0';
    (void)close(fd);
    return (int)got;
}

static int read_file_tail_bounded(const char *path, char *out, size_t cap) {
    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    struct stat st;
    off_t start = 0;
    size_t got = 0;
    ssize_t r;
    if (fd < 0) { return -errno; }
    if (fstat(fd, &st) == 0 && st.st_size > 0 && (uint64_t)st.st_size > (uint64_t)(cap - 1u)) {
        start = st.st_size - (off_t)(cap - 1u);
        if (lseek(fd, start, SEEK_SET) < 0) {
            (void)close(fd);
            return -EIO;
        }
    }
    while (got + 1u < cap) {
        r = read(fd, out + got, cap - 1u - got);
        if (r < 0) { if (errno == EINTR) { continue; } (void)close(fd); return -EIO; }
        if (r == 0) { break; }
        got += (size_t)r;
    }
    out[got] = '\0';
    (void)close(fd);
    return (int)got;
}

static const char *deploy_unit_for_id(const char *id) {
    if (strcmp(id, "cyberdeckd") == 0) { return "cyberdeck-daemon.service"; }
    if (strcmp(id, "cyberdeck-shell") == 0) { return "cyberdeck-desktop-autostart.service"; }
    return NULL;
}

static int save_rollback_meta(const char *dst, const char *bak, int mode_oct) {
    char tmp[PATH_MAX];
    char meta[PATH_MAX];
    int fd, n;
    size_t rl = strlen(ROLLBACK_DIR);
    if (rl + 20u >= sizeof(tmp)) { return -ENAMETOOLONG; }
    memcpy(tmp, ROLLBACK_DIR, rl);
    memcpy(tmp + rl, "/state.meta.tmp", 16u);
    memcpy(meta, ROLLBACK_DIR, rl);
    memcpy(meta + rl, "/state.meta", 12u);
    {
        char line[PATH_MAX + 512];
        n = snprintf(line, sizeof(line), "%s\n%s\n%o\n", dst, bak, (unsigned)mode_oct);
        if (n <= 0 || n >= (int)sizeof(line)) { return -EINVAL; }
        fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        if (fd < 0) { return -errno; }
        if (write_all(fd, (const uint8_t *)line, (size_t)n) != 0) {
            (void)close(fd); (void)unlink(tmp); return -EIO;
        }
        (void)close(fd);
        if (rename(tmp, meta) != 0) { (void)unlink(tmp); return -errno; }
    }
    return 0;
}

static int load_rollback_meta(char *dst, size_t dst_cap, char *bak, size_t bak_cap, mode_t *mode_out) {
    char meta[PATH_MAX];
    char buf[1024];
    char *p1, *p2, *p3;
    unsigned long mval = 0755;
    size_t rl = strlen(ROLLBACK_DIR);
    if (rl + 16u >= sizeof(meta)) { return -ENAMETOOLONG; }
    memcpy(meta, ROLLBACK_DIR, rl);
    memcpy(meta + rl, "/state.meta", 12u);
    if (read_file_bounded(meta, buf, sizeof(buf)) <= 0) { return -ENOENT; }
    p1 = strchr(buf, '\n'); if (!p1) { return -EINVAL; } *p1++ = '\0';
    p2 = strchr(p1, '\n');  if (!p2) { return -EINVAL; } *p2++ = '\0';
    p3 = strchr(p2, '\n');  if (p3) { *p3 = '\0'; }
    if (strlen(buf) >= dst_cap || strlen(p1) >= bak_cap) { return -ENAMETOOLONG; }
    mval = strtoul(p2, NULL, 8);
    if (mval != 0755 && mval != 0644) { mval = 0755; }
    memcpy(dst, buf, strlen(buf) + 1u);
    memcpy(bak, p1, strlen(p1) + 1u);
    *mode_out = (mode_t)mval;
    return 0;
}

static int copy_file_atomic_mode(const char *src, const char *dst, mode_t mode) {
    int sfd, dfd;
    char tmp[PATH_MAX];
    uint8_t buf[8192];
    ssize_t r;
    size_t dl = strlen(dst);
    if (dl + 8u >= sizeof(tmp)) { return -ENAMETOOLONG; }
    memcpy(tmp, dst, dl);
    memcpy(tmp + dl, ".cdnew", 7u);
    sfd = open(src, O_RDONLY | O_NOFOLLOW);
    if (sfd < 0) { return -errno; }
    dfd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, mode);
    if (dfd < 0) { (void)close(sfd); return -errno; }
    while ((r = read(sfd, buf, sizeof(buf))) > 0) {
        if (write_all(dfd, buf, (size_t)r) != 0) { (void)close(sfd); (void)close(dfd); (void)unlink(tmp); return -EIO; }
    }
    (void)close(sfd);
    (void)close(dfd);
    if (r < 0) { (void)unlink(tmp); return -EIO; }
    if (rename(tmp, dst) != 0) { (void)unlink(tmp); return -errno; }
    return 0;
}

static int configure_raw_tty(int fd) {
    struct termios tio;
    if (!isatty(fd)) { return 0; }
    if (tcgetattr(fd, &tio) != 0) { return -errno; }
    tio.c_iflag &= (tcflag_t)~(IGNBRK | BRKINT | PARMRK | ISTRIP | INLCR | IGNCR | ICRNL | IXON);
    tio.c_oflag &= (tcflag_t)~OPOST;
    tio.c_lflag &= (tcflag_t)~(ECHO | ECHONL | ICANON | ISIG | IEXTEN);
    tio.c_cflag &= (tcflag_t)~(CSIZE | PARENB);
    tio.c_cflag |= (tcflag_t)(CS8 | CREAD | CLOCAL);
    tio.c_cc[VMIN] = 0;
    tio.c_cc[VTIME] = 0;
    (void)cfsetispeed(&tio, B115200);
    (void)cfsetospeed(&tio, B115200);
    return tcsetattr(fd, TCSANOW, &tio) == 0 ? 0 : -errno;
}

static int load_dev_key(const char *path, uint8_t key[CDDV_KEY_MAX], size_t *out_len) {
    struct stat st;
    int fd;
    ssize_t n;
    if (lstat(path, &st) != 0 || !S_ISREG(st.st_mode)) { return -ENOENT; }
    if ((st.st_mode & 0077) != 0) { return -EPERM; }
    fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) { return -errno; }
    n = read(fd, key, CDDV_KEY_MAX);
    (void)close(fd);
    if (n < (ssize_t)CDDV_KEY_MIN) { secure_zero(key, CDDV_KEY_MAX); return -EINVAL; }
    *out_len = (size_t)n;
    return 0;
}

int main(int argc, char **argv) {
    const char *dev_path = NULL;
    const char *key_path = "/run/cyberdeck-dev/dev.key";
    int use_stdio = 0;
    int check_self = 0;
    int i, rfd = -1, wfd = -1, own_tty = 0;
    uint8_t key[CDDV_KEY_MAX];
    size_t key_len = 0;
    uint8_t nonce[32];
    int has_nonce = 0;
    int deploy_fd = -1;
    char deploy_id[48] = "";
    uint32_t deploy_expected_len = 0;
    uint32_t deploy_got = 0;
    char deploy_stage_path[PATH_MAX] = "";
    char last_rollback_dst[128] = "";
    char last_rollback_bak[PATH_MAX] = "";

    (void)signal(SIGPIPE, SIG_IGN);

    for (i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--stdio") == 0) { use_stdio = 1; }
        else if (strcmp(argv[i], "--device") == 0 && i + 1 < argc) { dev_path = argv[++i]; }
        else if (strcmp(argv[i], "--key") == 0 && i + 1 < argc) { key_path = argv[++i]; }
        else if (strcmp(argv[i], "--check-self") == 0) { check_self = 1; }
        else { fprintf(stderr, "Usage: %s (--device PATH | --stdio) [--key PATH] | --check-self\n", argv[0]); return 2; }
    }

    if (check_self) {
        /* RFC 4231 Test Case 2 HMAC-SHA256 vector check */
        const uint8_t k[] = "Jefe";
        const uint8_t d[] = "what do ya want for nothing?";
        uint8_t mac[32];
        static const uint8_t expect[32] = {
            0x5b,0xdc,0xc1,0x46,0xbf,0x60,0x75,0x4e,0x6a,0x04,0x24,0x26,0x08,0x95,0x75,0xc7,
            0x5a,0x00,0x3f,0x08,0x9d,0x27,0x39,0x83,0x9d,0xec,0x58,0xb9,0x64,0xec,0x38,0x43
        };
        int is_elf = 0;
        hmac_sha256(k, 4, d, 28, NULL, 0, mac);
        if (!ct_memeq(mac, expect, 32)) { fprintf(stderr, "HMAC self-test failed\n"); return 1; }
        if (allowed_deploy_target("../etc/passwd", &is_elf) != NULL) { return 1; }
        if (allowed_restart_unit("sshd.service") != NULL) { return 1; }
        if (allowed_deploy_target("cyberdeck-shell", &is_elf) == NULL || is_elf != 1) { return 1; }
        printf("CYBERDECK_DEVD_SELFCHECK=OK\n");
        return 0;
    }

    if (access(PROD_MARKER, F_OK) == 0) {
        fprintf(stderr, "cyberdeck-devd: disabled in production mode\n");
        return 0;
    }
    if (load_dev_key(key_path, key, &key_len) != 0) {
        fprintf(stderr, "cyberdeck-devd: valid 0600 dev key required at %s\n", key_path);
        return 3;
    }

    if (use_stdio) {
        rfd = STDIN_FILENO; wfd = STDOUT_FILENO;
    } else {
        if (dev_path == NULL) { fprintf(stderr, "missing --device\n"); secure_zero(key, sizeof(key)); return 2; }
        rfd = open(dev_path, O_RDWR | O_NOCTTY);
        if (rfd < 0) { fprintf(stderr, "open(%s) failed: %s\n", dev_path, strerror(errno)); secure_zero(key, sizeof(key)); return 4; }
        own_tty = 1;
        if (configure_raw_tty(rfd) != 0) { (void)close(rfd); secure_zero(key, sizeof(key)); return 4; }
        wfd = rfd;
    }

    if (mkdir(ROLLBACK_DIR, 0700) != 0 && errno != EEXIST) {
        fprintf(stderr, "cyberdeck-devd: failed to create %s\n", ROLLBACK_DIR);
        secure_zero(key, sizeof(key));
        if (own_tty && rfd >= 0) { (void)close(rfd); }
        return 5;
    }
    if (mkdir(STAGE_DIR, 0700) != 0 && errno != EEXIST) {
        fprintf(stderr, "cyberdeck-devd: failed to create %s\n", STAGE_DIR);
        secure_zero(key, sizeof(key));
        if (own_tty && rfd >= 0) { (void)close(rfd); }
        return 5;
    }

    for (;;) {
        uint8_t hdr[CDDV_HDR_SIZE];
        uint8_t body[CDDV_MAX_PAYLOAD + CDDV_TAG_SIZE];
        uint8_t op;
        uint16_t plen;
        uint32_t seq, expect_crc, actual_crc;
        int rc = read_exact(rfd, hdr, sizeof(hdr), use_stdio ? 10000u : 600000u);
        if (rc != 0) { break; }
        if (get_le32(hdr) != CDDV_MAGIC || hdr[4] != CDDV_VERSION) {
            (void)send_resp(wfd, 0, 0, ST_BAD_HDR, NULL, 0);
            continue;
        }
        op = hdr[5];
        plen = get_le16(hdr + 6);
        seq = get_le32(hdr + 8);
        expect_crc = get_le32(hdr + 12);
        if (plen > sizeof(body)) {
            (void)send_resp(wfd, op, seq, ST_TOO_LARGE, NULL, 0);
            break;
        }
        if (plen > 0 && read_exact(rfd, body, plen, 10000u) != 0) { break; }
        actual_crc = calc_crc32(hdr, 12, body, plen);
        if (actual_crc != expect_crc) {
            (void)send_resp(wfd, op, seq, ST_BAD_CRC, NULL, 0);
            continue;
        }

        if (op == OP_HELLO) {
            uint8_t hello_resp[36];
            if (getrandom(nonce, sizeof(nonce), 0) != (ssize_t)sizeof(nonce)) {
                (void)send_resp(wfd, op, seq, ST_IO_ERR, NULL, 0);
                continue;
            }
            has_nonce = 1;
            memcpy(hello_resp, nonce, 32);
            put_le32(hello_resp + 32, CDDV_MAX_PAYLOAD);
            (void)send_resp(wfd, op, seq, ST_OK, hello_resp, sizeof(hello_resp));
            continue;
        }

        /* Every non-HELLO command requires valid HMAC-SHA256 tag over (nonce || hdr[0..11] || payload). */
        if (!has_nonce || plen < CDDV_TAG_SIZE) {
            (void)send_resp(wfd, op, seq, ST_AUTH_FAIL, NULL, 0);
            continue;
        }
        {
            uint16_t raw_len = (uint16_t)(plen - CDDV_TAG_SIZE);
            uint8_t mac_in[32u + 12u];
            uint8_t expect_tag[32];
            memcpy(mac_in, nonce, 32);
            memcpy(mac_in + 32, hdr, 12);
            hmac_sha256(key, key_len, mac_in, sizeof(mac_in), body, raw_len, expect_tag);
            if (!ct_memeq(expect_tag, body + raw_len, CDDV_TAG_SIZE)) {
                (void)send_resp(wfd, op, seq, ST_AUTH_FAIL, NULL, 0);
                continue;
            }
            body[raw_len] = '\0';

            if (op == OP_STATUS || op == OP_HEALTH) {
                char resp[2048];
                char up[128] = "unknown", mem[512] = "unknown";
                int n;
                (void)read_file_bounded("/proc/uptime", up, sizeof(up));
                (void)read_file_bounded("/proc/meminfo", mem, 256);
                n = snprintf(resp, sizeof(resp),
                             "mode=DEV_CDC_ACM_AUTH\nemmc_writes=BLOCKED\nprod_disabled=false\nuptime=%s\n%s\n",
                             up, mem);
                if (n < 0) { n = 0; }
                if (n >= (int)sizeof(resp)) { n = (int)sizeof(resp) - 1; }
                (void)send_resp(wfd, op, seq, ST_OK, (const uint8_t *)resp, (uint16_t)n);
            } else if (op == OP_LOGS) {
                char logbuf[CDDV_MAX_RESP];
                int n = read_file_tail_bounded(DIAG_LATEST_LOG, logbuf, 32700u);
                if (n < 0) {
                    const char *m = "no_diag_snapshot_yet\n";
                    (void)send_resp(wfd, op, seq, ST_OK, (const uint8_t *)m, (uint16_t)strlen(m));
                } else {
                    (void)send_resp(wfd, op, seq, ST_OK, (const uint8_t *)logbuf, (uint16_t)n);
                }
            } else if (op == OP_DIAGNOSE) {
                char out[4096];
                int exc = 0;
                char *const av[] = { (char *)DIAG_COLLECT_BIN, NULL };
                int n = (access(DIAG_COLLECT_BIN, X_OK) == 0) ? run_fixed_capture(av, out, sizeof(out), &exc) : -ENOENT;
                if (n < 0) {
                    const char *m = "diag_collect_unavailable\n";
                    (void)send_resp(wfd, op, seq, ST_IO_ERR, (const uint8_t *)m, (uint16_t)strlen(m));
                } else {
                    (void)send_resp(wfd, op, seq, exc == 0 ? ST_OK : ST_IO_ERR, (const uint8_t *)out, (uint16_t)n);
                }
            } else if (op == OP_EXEC_RO) {
                const char *cmd = (const char *)body;
                char out[4096];
                int exc = 0, n = -1;
                if (strcmp(cmd, "whoami") == 0) {
                    char *const av[] = { "/usr/bin/whoami", NULL };
                    n = run_fixed_capture(av, out, sizeof(out), &exc);
                } else if (strcmp(cmd, "uname") == 0) {
                    char *const av[] = { "/usr/bin/uname", "-a", NULL };
                    n = run_fixed_capture(av, out, sizeof(out), &exc);
                } else if (strcmp(cmd, "free") == 0) {
                    char *const av[] = { "/usr/bin/free", "-m", NULL };
                    n = run_fixed_capture(av, out, sizeof(out), &exc);
                } else if (strcmp(cmd, "uptime") == 0) {
                    char *const av[] = { "/usr/bin/uptime", NULL };
                    n = run_fixed_capture(av, out, sizeof(out), &exc);
                } else if (strcmp(cmd, "ls-drm") == 0) {
                    char *const av[] = { "/bin/ls", "-la", "/dev/dri", NULL };
                    n = run_fixed_capture(av, out, sizeof(out), &exc);
                } else if (strcmp(cmd, "ls-input") == 0) {
                    char *const av[] = { "/bin/ls", "-la", "/dev/input", NULL };
                    n = run_fixed_capture(av, out, sizeof(out), &exc);
                } else {
                    (void)send_resp(wfd, op, seq, ST_FORBIDDEN, NULL, 0);
                    continue;
                }
                if (n < 0) { (void)send_resp(wfd, op, seq, ST_IO_ERR, NULL, 0); }
                else { (void)send_resp(wfd, op, seq, exc == 0 ? ST_OK : ST_IO_ERR, (const uint8_t *)out, (uint16_t)n); }
            } else if (op == OP_LISTAPPS) {
                char out[1024];
                int n = snprintf(out, sizeof(out),
                    "terminal_builtin=%d\nfiles_builtin=%d\nsettings_builtin=%d\ndiagnostics_builtin=%d\nfoot_bin=%d\ncyberdeckd=%d\ncyberdeck_shell=%d\ncyberdeck_firstboot=%d\n",
                    access("/usr/bin/cyberdeck-shell", X_OK) == 0,
                    access("/usr/bin/cyberdeck-shell", X_OK) == 0,
                    access("/usr/bin/cyberdeck-shell", X_OK) == 0,
                    access("/usr/bin/cyberdeck-shell", X_OK) == 0,
                    access("/usr/bin/foot", X_OK) == 0,
                    access("/usr/bin/cyberdeckd", X_OK) == 0,
                    access("/usr/bin/cyberdeck-shell", X_OK) == 0,
                    access("/usr/bin/cyberdeck-firstboot", X_OK) == 0);
                if (n < 0) { n = 0; }
                if (n >= (int)sizeof(out)) { n = (int)sizeof(out) - 1; }
                (void)send_resp(wfd, op, seq, ST_OK, (const uint8_t *)out, (uint16_t)n);
            } else if (op == OP_RESTART) {
                const char *unit = allowed_restart_unit((const char *)body);
                char out[1024];
                int exc = 0;
                if (unit == NULL) { (void)send_resp(wfd, op, seq, ST_FORBIDDEN, NULL, 0); continue; }
                {
                    char *const av[] = { "/bin/systemctl", "restart", (char *)unit, NULL };
                    int n = run_fixed_capture(av, out, sizeof(out), &exc);
                    (void)send_resp(wfd, op, seq, (n >= 0 && exc == 0) ? ST_OK : ST_IO_ERR,
                                    (const uint8_t *)(n > 0 ? out : ""), n > 0 ? (uint16_t)n : 0);
                }
            } else if (op == OP_DEPLOY_BEGIN) {
                /* Payload: "<id>:<byte_len>" */
                char *sep = strchr((char *)body, ':');
                char *sz_end = NULL;
                int is_elf = 0;
                unsigned long sz = 0;
                size_t id_len;
                size_t stage_dir_len = strlen(STAGE_DIR);
                if (sep == NULL) { (void)send_resp(wfd, op, seq, ST_BAD_ARG, NULL, 0); continue; }
                *sep = '\0';
                if (allowed_deploy_target((const char *)body, &is_elf) == NULL) {
                    (void)send_resp(wfd, op, seq, ST_FORBIDDEN, NULL, 0); continue;
                }
                id_len = strlen((const char *)body);
                if (id_len == 0 || id_len >= sizeof(deploy_id) ||
                    stage_dir_len + 1u + id_len + 7u > sizeof(deploy_stage_path)) {
                    (void)send_resp(wfd, op, seq, ST_BAD_ARG, NULL, 0); continue;
                }
                errno = 0;
                sz = strtoul(sep + 1, &sz_end, 10);
                if (errno != 0 || sz_end == sep + 1 || *sz_end != '\0' ||
                    sz == 0 || sz > CDDV_MAX_DEPLOY) {
                    (void)send_resp(wfd, op, seq, ST_TOO_LARGE, NULL, 0); continue;
                }
                if (deploy_fd >= 0) { (void)close(deploy_fd); deploy_fd = -1; }
                memcpy(deploy_id, body, id_len + 1u);
                memcpy(deploy_stage_path, STAGE_DIR, stage_dir_len);
                deploy_stage_path[stage_dir_len] = '/';
                memcpy(deploy_stage_path + stage_dir_len + 1u, deploy_id, id_len);
                memcpy(deploy_stage_path + stage_dir_len + 1u + id_len, ".stage", 7u);
                deploy_fd = open(deploy_stage_path, O_WRONLY | O_CREAT | O_TRUNC, 0700);
                if (deploy_fd < 0) { (void)send_resp(wfd, op, seq, ST_IO_ERR, NULL, 0); continue; }
                deploy_expected_len = (uint32_t)sz;
                deploy_got = 0;
                (void)send_resp(wfd, op, seq, ST_OK, NULL, 0);
            } else if (op == OP_DEPLOY_DATA) {
                if (deploy_fd < 0 || raw_len == 0 || deploy_got + raw_len > deploy_expected_len) {
                    (void)send_resp(wfd, op, seq, ST_BAD_ARG, NULL, 0); continue;
                }
                if (write_all(deploy_fd, body, raw_len) != 0) {
                    (void)close(deploy_fd); deploy_fd = -1; (void)unlink(deploy_stage_path);
                    (void)send_resp(wfd, op, seq, ST_IO_ERR, NULL, 0); continue;
                }
                deploy_got += raw_len;
                (void)send_resp(wfd, op, seq, ST_OK, NULL, 0);
            } else if (op == OP_DEPLOY_COMMIT) {
                /* Payload: 64-char expected SHA-256 hex */
                char actual_hex[65];
                int is_elf = 0;
                const char *dst = allowed_deploy_target(deploy_id, &is_elf);
                if (deploy_fd >= 0) { (void)close(deploy_fd); deploy_fd = -1; }
                if (dst == NULL || deploy_got != deploy_expected_len || raw_len != 64u) {
                    (void)unlink(deploy_stage_path);
                    (void)send_resp(wfd, op, seq, ST_VERIFY_FAIL, NULL, 0); continue;
                }
                if (sha256_file_hex(deploy_stage_path, actual_hex) != 0 ||
                    memcmp(actual_hex, body, 64u) != 0) {
                    (void)unlink(deploy_stage_path);
                    (void)send_resp(wfd, op, seq, ST_VERIFY_FAIL, NULL, 0); continue;
                }
                if (is_elf && !verify_elf64_aarch64(deploy_stage_path)) {
                    (void)unlink(deploy_stage_path);
                    (void)send_resp(wfd, op, seq, ST_VERIFY_FAIL, NULL, 0); continue;
                }
                {
                    size_t rb_dir_len = strlen(ROLLBACK_DIR);
                    size_t id_len = strlen(deploy_id);
                    size_t dst_len = strlen(dst);
                    char prev_bak[PATH_MAX];
                    char new_bak[PATH_MAX];
                    int had_backup = 0;
                    mode_t fmode = is_elf ? 0755 : 0644;
                    if (rb_dir_len + 1u + id_len + 5u > sizeof(new_bak) ||
                        dst_len >= sizeof(last_rollback_dst)) {
                        (void)unlink(deploy_stage_path);
                        (void)send_resp(wfd, op, seq, ST_IO_ERR, NULL, 0); continue;
                    }
                    memcpy(prev_bak, last_rollback_bak, sizeof(prev_bak));
                    memcpy(new_bak, ROLLBACK_DIR, rb_dir_len);
                    new_bak[rb_dir_len] = '/';
                    memcpy(new_bak + rb_dir_len + 1u, deploy_id, id_len);
                    memcpy(new_bak + rb_dir_len + 1u + id_len, ".bak", 5u);
                    if (access(dst, F_OK) == 0) {
                        if (copy_file_atomic_mode(dst, new_bak, fmode) != 0) {
                            (void)unlink(deploy_stage_path);
                            (void)send_resp(wfd, op, seq, ST_IO_ERR, (const uint8_t *)"BACKUP_FAIL\n", 12);
                            continue;
                        }
                        had_backup = 1;
                    }
                    if (copy_file_atomic_mode(deploy_stage_path, dst, fmode) != 0) {
                        (void)unlink(deploy_stage_path);
                        (void)send_resp(wfd, op, seq, ST_IO_ERR, NULL, 0); continue;
                    }
                    (void)unlink(deploy_stage_path);
                    /* Enforce exactly one rolling rollback generation on disk. */
                    if (had_backup) {
                        if (prev_bak[0] != '\0' && strcmp(prev_bak, new_bak) != 0) {
                            (void)unlink(prev_bak);
                        }
                        memcpy(last_rollback_bak, new_bak, strlen(new_bak) + 1u);
                        memcpy(last_rollback_dst, dst, dst_len + 1u);
                        if (save_rollback_meta(last_rollback_dst, last_rollback_bak, (int)fmode) != 0) {
                            (void)send_resp(wfd, op, seq, ST_IO_ERR, (const uint8_t *)"META_FAIL\n", 10);
                            continue;
                        }
                    }
                    {
                        const char *unit = deploy_unit_for_id(deploy_id);
                        if (unit != NULL && access("/bin/systemctl", X_OK) == 0) {
                            char out[1024];
                            int exc = 0;
                            char *const av_r[] = { "/bin/systemctl", "restart", (char *)unit, NULL };
                            char *const av_c[] = { "/bin/systemctl", "is-active", "--quiet", (char *)unit, NULL };
                            int nr = run_fixed_capture(av_r, out, sizeof(out), &exc);
                            int hc = 1;
                            if (nr >= 0 && exc == 0) {
                                (void)run_fixed_capture(av_c, out, sizeof(out), &hc);
                            }
                            if (nr < 0 || exc != 0 || hc != 0) {
                                if (had_backup && copy_file_atomic_mode(new_bak, dst, fmode) == 0) {
                                    (void)run_fixed_capture(av_r, out, sizeof(out), &exc);
                                    (void)send_resp(wfd, op, seq, ST_ROLLED_BACK, (const uint8_t *)"AUTO_ROLLED_BACK\n", 17);
                                } else {
                                    (void)send_resp(wfd, op, seq, ST_IO_ERR, (const uint8_t *)"HEALTH_FAIL\n", 12);
                                }
                                continue;
                            }
                        }
                    }
                }
                (void)send_resp(wfd, op, seq, ST_OK, (const uint8_t *)"DEPLOYED\n", 9);
            } else if (op == OP_ROLLBACK) {
                mode_t rmode = 0755;
                if (last_rollback_dst[0] == '\0') {
                    (void)load_rollback_meta(last_rollback_dst, sizeof(last_rollback_dst),
                                             last_rollback_bak, sizeof(last_rollback_bak), &rmode);
                } else {
                    rmode = strstr(last_rollback_dst, "/etc/") ? 0644 : 0755;
                }
                if (last_rollback_dst[0] == '\0' || access(last_rollback_bak, F_OK) != 0) {
                    (void)send_resp(wfd, op, seq, ST_IO_ERR, NULL, 0); continue;
                }
                if (copy_file_atomic_mode(last_rollback_bak, last_rollback_dst, rmode) != 0) {
                    (void)send_resp(wfd, op, seq, ST_IO_ERR, NULL, 0); continue;
                }
                (void)send_resp(wfd, op, seq, ST_OK, (const uint8_t *)"ROLLED_BACK\n", 12);
            } else {
                (void)send_resp(wfd, op, seq, ST_FORBIDDEN, NULL, 0);
            }
        }
    }

    if (deploy_fd >= 0) { (void)close(deploy_fd); }
    secure_zero(key, sizeof(key));
    secure_zero(nonce, sizeof(nonce));
    if (own_tty && rfd >= 0) { (void)close(rfd); }
    return 0;
}
