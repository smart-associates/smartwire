/*
 * smartwire.c — Smart Associates open-source C client library for IBM Netezza.
 *
 * The whole library is this one file (plus include/smartwire.h) so FFI
 * consumers can vendor it directly. Ported from Smart Associates'
 * fully-debugged JDBC/Rust/.NET/Perl/Ruby/Elixir/R/Julia drivers and
 * verified live against NPS 7.2 (MD5 auth) and NPS 11.2 (SHA-256 auth).
 * Every framing rule here was confirmed by raw wire capture — see the
 * program's PROTOCOL.md for the byte-level specification.
 *
 * Build:  cc -O2 -fPIC -shared -o libsmartwire.so src/smartwire.c -Iinclude -lssl -lcrypto -ldl
 * or without TLS support:  cc -DSMARTWIRE_NO_TLS -O2 ... (no OpenSSL needed)
 *
 * MD5 and SHA-256 for the login handshake are implemented in-file (they
 * hash ~20 bytes once per connection) so the SMARTWIRE_NO_TLS build has zero
 * dependencies whatsoever.
 *
 * Kerberos (smartwire_connect_kerberos) is a RUNTIME capability, never a
 * build-time one: the GSSAPI library is dlopen()ed on first use, so this file
 * compiles and password auth works identically on a host with no Kerberos
 * development headers, runtime, or configuration at all. (-ldl is part of
 * glibc itself — it adds no package dependency; on glibc >= 2.34 dlopen lives
 * in libc and the flag is a no-op kept for older systems.)
 */

#include "smartwire.h"

#include <ctype.h>
#include <dirent.h>   /* the time zone list of the session settings */
#include <dlfcn.h>
#include <fcntl.h>
#include <errno.h>
#include <limits.h>
#include <locale.h>
#include <math.h>     /* HUGE_VAL (a macro: no libm) */
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>   /* strncasecmp */
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#ifndef SMARTWIRE_NO_TLS
#include <openssl/ssl.h>
/* X509_VERIFY_PARAM_* and the X509_CHECK_FLAG_* hostname flags used by
 * ssl_verify="full" live here, not in ssl.h. */
#include <openssl/x509v3.h>
#include <openssl/err.h>   /* real handshake failure reasons, not "handshake failed" */
#endif

/* ---- wire constants ------------------------------------------------------ */

enum {
    HSV2_CLIENT_BEGIN = 1, HSV2_DB = 2, HSV2_USER = 3, HSV2_REMOTE_PID = 6,
    HSV2_CLIENT_TYPE = 8, HSV2_PROTOCOL = 9, HSV2_SSL_NEGOTIATE = 11,
    HSV2_SSL_CONNECT = 12, HSV2_64BIT_VARLENA = 17, HSV2_CLIENT_DONE = 1000,
    CP_VERSION_5 = 5,
};

/*
 * THE MASTER KEY (verified live NPS 7.2 + 11.2): announce as a "blessed"
 * client type and the appliance treats us as trusted on EVERY generation —
 * external tables, describes and decoding all work through one code path.
 * smartwire announces ODBC (2); use REMOTESOURCE 'odbc' in external-table SQL.
 */
enum { CLIENT_TYPE_ODBC = 2 };

/*
 * Auth codes. Two Kerberos codes exist and BOTH are implemented: the
 * appliance picks which one it offers from the announced CLIENT_TYPE, and
 * because smartwire announces ODBC (2) it is offered the LEGACY code 2 on
 * NPS 7.2 (a live client-type sweep showed only types 3 and 11 get code 7).
 * Code 7 is still implemented so the driver keeps working if a future
 * appliance/hba combination offers it — see krb_auth_sendauth/krb_auth_gss.
 */
enum { AUTH_OK = 0, AUTH_KRB5 = 2, AUTH_PASSWORD = 3, AUTH_MD5 = 5,
       AUTH_SHA256 = 6, AUTH_GSS = 7, AUTH_GSS_CONTINUE = 8 };
enum { EXTAB_DATA = 1, EXTAB_ERROR = 2, EXTAB_DONE = 3 };

/* dbos field type codes (the DBOS engine enum, not PG OIDs) */
enum {
    T_DOUBLE = 2, T_INT = 3, T_FLOAT = 4, T_DATE = 6, T_NUMERIC = 7,
    T_TIME = 8, T_TIMESTAMP = 9, T_INTERVAL = 10, T_TIMETZ = 11, T_BOOL = 12,
    T_INT1 = 13, T_BINARY = 14, T_CHAR = 15, T_VARCHAR = 16, T_UNKNOWN = 18,
    T_INT2 = 19, T_INT8 = 20, T_VARFIXEDCHAR = 21, T_GEOMETRY = 22,
    T_VARBINARY = 23, T_NCHAR = 25, T_NVARCHAR = 26, T_JSON = 30,
    T_JSONB = 31, T_JSONPATH = 32,
};

/* ---- structs ------------------------------------------------------------- */

/* (#188) The deadlines of one running statement. sw_run_ex() keeps one on
 * its stack and points c->q at it; reads outside a statement (the login)
 * have no deadline. */
typedef struct {
    long long timeout_at;      /* monotonic ms; 0 = no timeout */
    long long drain_at;        /* monotonic ms; 0 = no cancel yet */
    int timeout_ms;
    int timed_out;             /* the timeout sent the cancel */
    int user_cancelled;        /* smartwire_cancel() ran during the statement */
    int resent;                /* the second CancelRequest went out (addendum 4) */
    /* (#816) smartwire_stream_close() reads the rest and drops it, with no
     * cancel (owner decision). A wait of more than idle_ms for the next data
     * fails the read, so a silent server cannot block the close. The limit
     * starts again at each read. 0 = no limit. */
    int idle_ms;
    int idle_expired;          /* the limit passed: close with no cancel */
    unsigned start_epoch;
    /* (#1065, session-settings 9.10.1) tmo_fired: the query timeout has
     * passed (its cancel is held or sent). cancel_sent: a CancelRequest of
     * this statement really went out. saw_cancel_err: the answer held the
     * cancel error of the server, so the cancel did not arrive late. */
    int tmo_fired;
    int cancel_sent;
    int saw_cancel_err;
    /* (#1065) The bounds of a held cancel, counted by the reader from the
     * moment it first sees the hold: late_since (0 = no hold seen) and the
     * bytes read since then. A stream moves late_since on by the time that
     * the caller held a row, so only the read time of the library counts. */
    long long late_since;
    long long late_bytes;
} sw_qstate;

/* (#948) The decode of CHAR, VARCHAR and VARFIXEDCHAR bytes. 0 is LATIN9,
 * so a zeroed struct keeps the behaviour from before the option. */
enum { SW_ENC_LATIN9 = 0, SW_ENC_LATIN1 = 1, SW_ENC_UTF8 = 2 };
/* (#1063, session-settings 9.11) The decode of JSON, JSONB and JSONPATH
 * values. 0 is auto, so a zeroed struct gets the rule of the contract. */
enum { SW_JSON_AUTO = 0, SW_JSON_UTF8 = 1, SW_JSON_LATIN9 = 2 };

typedef struct { /* per-statement dbos descriptor from the 'X' message */
    int nulls_allowed, fixed_fields_size, num_fields;
    int32_t *ftype, *fsize, *foffset, *fphys, *ffixed;
    /* (#948) The connection's char_varchar_encoding, copied in at each 'X'.
     * After a DBOS_ENC result, bad_off and bad_byte name the first byte
     * that is not valid UTF-8, for the error text. */
    int cv_enc;
    int json_enc;  /* (#1063) SW_JSON_*, copied in at each 'X' */
    size_t bad_off;
    int bad_byte;
} nz_dbos;

struct smartwire_conn {
    int fd;
#ifndef SMARTWIRE_NO_TLS
    SSL_CTX *ssl_ctx;
    SSL *ssl;      /* non-NULL once the session is TLS */
#endif
    long long update_count;
    char err[512];
    /* (#817) The last server error text (cut) and its SQLSTATE from the
     * rules; "" when no rule matched. smartwire_sqlstate() gives the code
     * only while c->err still holds that text. */
    char *srv_err;             /* the full server text (malloc), or NULL */
    char srv_state[6];
    char state_out[6];
    nz_dbos dbos;  /* valid while dbos.ftype != NULL */
    int cv_enc;    /* (#948) SW_ENC_*: decode of CHAR and VARCHAR columns */
    int json_enc;  /* (#1063) SW_JSON_*: decode of JSON, JSONB and JSONPATH */
    /* GH #5: owned copy — the caller's opts struct may be stack memory that is
     * gone by the time an external-table statement runs. NULL = unrestricted. */
    char *local_data_dir;
    /* (#656) 0 = an unload refuses a file that exists already (the default);
     * 1 = an unload replaces it. Set by smartwire_set_unload_overwrite(). */
    int unload_overwrite;
    /* (#656) 1 = when the unload name is taken, write NAME.YYYYMMDD-HHMMSS
     * (then .2, .3, ...). unload_overwrite wins when both are set. */
    int unload_timestamp;
    int ext_exists;    /* (#656) set when the last write open met an existing name */
    int ext_log_open;  /* (#656) a log open: an existing FIFO counts as a taken name */
    /* (#862) The unload file that this statement created by an exclusive
     * create: the path to remove, and the device and inode of the opened
     * file. none when the statement made no file (overwrite, a FIFO). It
     * belongs to ONE statement: the CommandComplete tag clears it, so an error
     * of a later statement of the same SQL text never removes it. */
    int unl_dirfd;       /* the directory that holds it, opened from the kernel path of the opened file; -1 = none */
    char *unl_name;      /* its name in that directory */
    dev_t unl_dev;
    ino_t unl_ino;
    /* A containment refusal cannot abandon the statement where it happens: the
     * external-table data channel is mid-conversation, and returning early
     * leaves the connection one message out of phase for every later statement
     * (the same desync trap as surfacing a server 'E' without draining to 'Z').
     * So the refusal is RECORDED, the protocol is carried to its normal end
     * with the data discarded, and the statement fails once the server is
     * ready again. */
    int ext_refused;
    char ext_refused_err[512];
    /* (#292) A load that failed on the client: the 12-byte ERROR frame went
     * out, and the server's answer ('x', 'e', 'E', 'Z') is still to be read.
     * ext_load_local is the local reason; ext_load_srv is the server text. */
    int ext_load_failed;
    char ext_load_local[512];
    char ext_load_srv[256];
    /* (B2) The load guard (smartwire_load_guard_begin). While guard_file is
     * set, the server may read only that one file (same device and inode),
     * may not unload, and its log files go only into guard_dir. */
    char *guard_file, *guard_dir;
    dev_t guard_dev;
    ino_t guard_ino;
    int guard_served;          /* the server read the guard file to its end */
    /* (#29) Set when the server ended the session after our load ERROR
     * frame; every later call fails at once instead of hanging or reading
     * a dead socket. */
    int closed;

    /* (#153) Transaction state, kept from the command tags. NPS sends
     * ReadyForQuery with an EMPTY body (no transaction-status byte), and after
     * an error inside a transaction it answers every later statement with the
     * tag "*ABORT STATE*" and no error, and COMMIT with the tag "COMMIT" while
     * it rolls back. Only the client can know that the transaction failed. */
    int in_tx;
    int in_tx_block;   /* (B1) inside smartwire_transaction(): the caller may not end the transaction */
    int tx_failed;

    /* (#153) One result per statement of the last call, in order. A multi-
     * statement string gives several; smartwire_next_result() hands them out. */
    smartwire_result **results;
    int nresults, result_pos;
    /* (#153) The error of statement k in a multi-statement string, held back
     * by smartwire_query_multi() until the caller has read results 1..k-1. */
    char deferred_err[512];
    int has_deferred_err;

    /* (#153) NoticeResponse texts of the last call (EXPLAIN plans, SHOW
     * answers, "already a transaction in progress", ...): a ring of the
     * newest SW_MAX_NOTICES, plus an optional callback for every notice. */
    char *notices[100];
    int notice_start, nnotices;
    size_t notice_bytes;       /* total text kept, at most SW_MAX_NOTICE_BYTES */
    smartwire_notice_fn notice_fn;
    void *notice_arg;
    /* (#153) Set while a query call runs, including its notice callbacks. A
     * callback that calls back into this connection is refused, so it cannot
     * read or change the state of the call that is still running. */
    int busy;
    int notices_dropped;       /* notices of the last call that were not kept */

    /* (#188) Cancel and timeout. peer, have_key, be_pid and be_key are set
     * once at login and never change, so smartwire_cancel() may read them
     * from another thread. The atomics are the only state shared with it. */
    struct sockaddr_storage peer;
    socklen_t peerlen;
    int have_key;
    uint32_t be_pid, be_key;   /* BackendKeyData ('K'); never logged */
    int query_timeout_ms;      /* 0 = none */
    sw_qstate *q;              /* the running statement, or NULL */
    atomic_uint cancel_epoch;  /* +1 for each smartwire_cancel() request */
    /* (#188, F2 addendum 3) The cancel lock. It guards ONLY these fields,
     * never the socket: smartwire_cancel() checks stmt_no under it just
     * before it sends, and the end of every call waits under it until no
     * CancelRequest is in flight. So a cancel never reaches a later
     * statement. */
    pthread_mutex_t cancel_mu;
    pthread_cond_t cancel_cv;
    unsigned long stmt_seq;    /* statements sent so far */
    unsigned long stmt_no;     /* the running statement; 0 = idle */
    int cancel_inflight;       /* CancelRequests whose EOF read has not ended */
    /* (#1065, session-settings 9.10.1) A CancelRequest that reaches NPS
     * after the 'Z' of the statement, while the session is idle in a
     * transaction, aborts that transaction. So a timeout or a
     * smartwire_cancel() sends at once only when the reader waits on the
     * server, an external-table load sends its file, or a cancel of this
     * statement went out already. Else the cancel is HELD while the reader
     * takes the bytes that are already here. cancel_mu guards these fields. */
    int sock_waiting;          /* the reader waits in poll() for the server */
    int ext_loading;           /* an external-table load sends its file */
    int stmt_answered;         /* the reader has read the 'Z': nothing to cancel */
    int sent_count;            /* CancelRequests of this statement that went out */
    int held;                  /* a cancel waits for the reader */
    int held_timeout;          /* the held cancel comes from the query timeout */
    long long held_cap;        /* the wall-clock bound of the held cancel */
    atomic_int held_flag;      /* copy of held for the lock-free read path */
    atomic_int sent_timeout;   /* the first sent cancel came from the query timeout */
    /* (#1065) smartwire_cancel_signal() sets it; the reader takes it. */
    atomic_int cancel_req;
    /* (#1065) The watcher thread sends a held cancel at held_cap, also when
     * the caller does not read (a paused stream). It starts at the first
     * hold and ends in smartwire_close(). */
    pthread_t watcher;
    int watcher_on, watcher_stop;
    /* (#1065) Reader only. A cancel went out for the last statement, its
     * answer held no cancel error, and a transaction is open: the cancel
     * can have reached the server after the 'Z'. The server then sends a
     * late 'E' and 'Z'. The next statement reads them first. */
    int late_possible;
    /* (#188 review) After the login the socket is NON-BLOCKING, so a read is
     * tried first and poll() runs only when no data is there. A read outside
     * a statement waits at most io_timeout_ms (0 = no limit). */
    int nonblocking;
    int io_timeout_ms;
    /* (#816) The open stream, or NULL. While a stream is open, every other
     * query call on the connection is refused: the socket still carries the
     * rest of the stream's answer. */
    struct smartwire_stream *stream;
    /* (#816) The drain timeout of an early stream end, in ms; 0 = none. */
    int drain_timeout_ms;
    /* (#948) The NPS version of the session for the catalog rows, read once
     * by the first catalog call; nps_nver = 0 means not read yet. */
    int nps_ver[8];
    int nps_nver;
    /* The identifier_case of the server ("UPPERCASE" on NPS), read once by
     * the first named catalog call that gets a plain name; "" = not read
     * yet. A plain name folds with it (CATALOG-AND-LOAD.md section 5.1). */
    char ident_case[24];
};
#define SW_MAX_NOTICES 100

/* (#816) The state of one answer while the library reads it. A normal call
 * keeps it on the stack. A stream keeps it in the smartwire_stream, so that
 * smartwire_stream_next() goes on where the last call stopped. */
typedef struct {
    const char *sql;
    /* res = the result of the statement being read; NULL between statements.
     * Each CommandComplete 'C' closes one statement (live NPS 7.2 and 11.2:
     * "SELECT 1; SELECT 2" gives P T D C P T D C Z). */
    smartwire_result *res;
    FILE *unload;
    int have_err;              /* a statement error is recorded in c->err */
    /* (#264) Set just before a `goto fail` when the failing message was read
     * whole: the stream is in step, so cancel and drain, and keep the
     * connection. Every other failure lost the position. */
    int at_boundary;
    int ntags;                 /* CommandComplete tags read so far (#251) */
    /* (#282) A notice of the statement being read that says "COMMIT
     * ignored"; empty between statements. */
    char ignored[256];
    /* (#816) Stream mode. sres is the row set that the stream hands out: the
     * stream owns it, so the reader never frees it and never puts it into
     * c->results. It holds one row at a time. */
    int stream;
    smartwire_result *sres;
    long long rows_out;        /* rows handed out from sres */
    int skip_rows;             /* a later row-returning statement: drop its rows */
    int discard;               /* smartwire_stream_close(): drop all that comes */
    /* (#948) The recorded statement error is the client decode error of
     * char_varchar_encoding. A later server error must still reach the
     * caller (see the 'E' branch). */
    int enc_err;
    /* (#1065) late_first: the late answer of a cancel can still come
     * before the answer of this statement (smartwire_conn.late_possible).
     * seen_msg: a message of this answer was read. late_skip_z: the 'Z'
     * that comes next ends the late answer, not the answer of this
     * statement. */
    int late_first, seen_msg, late_skip_z;
    /* (B2) An 'x' parser abort was read. The server ends the statement
     * itself ('e', 'E', 'Z'): the reader goes on to 'Z' and keeps the
     * connection; no cancel goes out for it. */
    int parser_abort;
} sw_rd;
#define SW_MAX_NOTICE_BYTES (1024 * 1024)

/* Record an external-table containment refusal without disturbing the wire. */
static void ext_refuse(smartwire_conn *c)
{
    if (!c->ext_refused) {                 /* keep the FIRST reason */
        c->ext_refused = 1;
        snprintf(c->ext_refused_err, sizeof c->ext_refused_err, "%s", c->err);
    }
}

struct smartwire_result {
    int ncols, nrows, cap;
    char **names;
    int32_t *oids;
    char ***rows;  /* rows[r][c] — malloc'd UTF-8, NULL = SQL NULL */
    size_t **lens; /* (#532) lens[r][c] = byte length; lens[r] NULL = use strlen */
    char *tag;     /* (#153) command tag of this statement, NULL if none */
    long long update_count;   /* (#153) from the tag; -1 when it has none */
};

/* ---- small helpers ------------------------------------------------------- */

static void nz_set_err(smartwire_conn *c, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(c->err, sizeof c->err, fmt, ap);
    va_end(ap);
}

/* ---- cancel and timeout (#188) -------------------------------------------- */

/* NPS 7.2 aborts the backend and restarts the WHOLE system when a client
 * closes its socket while a statement runs. So a timeout or a cancel never
 * closes the socket first: (1) send the CancelRequest on a new socket and
 * wait until the server closes it, (2) read the answer to 'Z' within ONE
 * deadline, (3) close only when (1) or (2) fails. */
static void put_i32(unsigned char *p, uint32_t v);
static int sw_drain_ms = 10000;       /* the whole drain after a cancel */
static int sw_cancel_io_ms = 5000;    /* connect + write + read to EOF */

static long long sw_now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* Wait until fd is ready for ev, at most until the absolute time `until`.
 * Returns 0 when ready, -1 on timeout or error. */
static int sw_poll_until(int fd, short ev, long long until)
{
    for (;;) {
        long long left = until - sw_now_ms();
        if (left <= 0) { errno = ETIMEDOUT; return -1; }   /* not a stale errno */
        struct pollfd p = { fd, ev, 0 };
        int r = poll(&p, 1, (int)(left > 1000 ? 1000 : left));
        if (r > 0) {
            if (!(p.revents & (POLLERR | POLLNVAL)) || (p.revents & ev)) return 0;
            /* An error with nothing to read or write: the caller prints
             * strerror(errno), so errno must name THIS error, not an old
             * one. */
            int soerr = 0;
            socklen_t sl = sizeof soerr;
            if (p.revents & POLLNVAL) errno = EBADF;
            else if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &sl) == 0 && soerr) errno = soerr;
            else errno = EIO;
            return -1;
        }
        if (r < 0 && errno != EINTR) return -1;
    }
}

/* (#746) A write to a socket that the peer closed raises SIGPIPE, and the
 * default action ends the host process. The library must return an error
 * instead. Plain sockets send with MSG_NOSIGNAL (Linux, BSD). macOS has no
 * MSG_NOSIGNAL, so every socket gets SO_NOSIGPIPE. OpenSSL writes with its
 * own write() call, so on the other systems the TLS calls run with SIGPIPE
 * blocked, and a SIGPIPE that the call raised is removed before the mask is
 * restored. A SIGPIPE that was pending before the call stays pending. */
#ifdef MSG_NOSIGNAL
#define SW_SEND_FLAGS MSG_NOSIGNAL
#else
#define SW_SEND_FLAGS 0
#endif

static void sw_nosigpipe_fd(int fd)
{
#ifdef SO_NOSIGPIPE
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#else
    (void)fd;
#endif
}

#if !defined(SMARTWIRE_NO_TLS) && !defined(SO_NOSIGPIPE)
typedef struct { sigset_t old; int was_pending; } sw_sigpipe_guard;

static void sw_sigpipe_block(sw_sigpipe_guard *g)
{
    sigset_t s, p;
    sigemptyset(&s); sigaddset(&s, SIGPIPE);
    sigemptyset(&p);
    g->was_pending = sigpending(&p) == 0 && sigismember(&p, SIGPIPE) == 1;
    pthread_sigmask(SIG_BLOCK, &s, &g->old);
}

static void sw_sigpipe_unblock(sw_sigpipe_guard *g)
{
    if (!g->was_pending) {
        sigset_t s, p;
        sigemptyset(&s); sigaddset(&s, SIGPIPE);
        sigemptyset(&p);
        if (sigpending(&p) == 0 && sigismember(&p, SIGPIPE) == 1) {
            struct timespec zero = {0, 0};
            while (sigtimedwait(&s, NULL, &zero) < 0 && errno == EINTR) {}
        }
    }
    pthread_sigmask(SIG_SETMASK, &g->old, NULL);
}
#define SW_SIGPIPE_BEGIN { sw_sigpipe_guard sw_sg; sw_sigpipe_block(&sw_sg);
#define SW_SIGPIPE_END     sw_sigpipe_unblock(&sw_sg); }
#else
#define SW_SIGPIPE_BEGIN {
#define SW_SIGPIPE_END   }
#endif

#if !defined(SMARTWIRE_NO_TLS) && defined(MSG_NOSIGNAL)
/* (#746 reopened) The guard above covered SSL_write and SSL_connect only.
 * OpenSSL also writes from SSL_read (an alert after a bad record or an
 * unexpected EOF), from SSL_shutdown and from a renegotiation. On a dead
 * peer that write() raised SIGPIPE and killed the host process (exit 141).
 * A guard around each call is easy to forget at the next call site, so the
 * TLS session gets its own socket BIO that sends with MSG_NOSIGNAL. Every
 * byte that OpenSSL writes goes through sw_bio_write(), so no SSL_* call
 * can raise SIGPIPE, and the process-wide SIGPIPE action stays unchanged.
 * The BIO copies the behaviour of BIO_s_socket that libssl reads: the
 * retry flags, the EOF flag (OpenSSL 3 needs it to report an unexpected
 * EOF) and the fd. It never closes the fd: smartwire_close() does. */
static int sw_bio_fd(BIO *b) { return (int)(intptr_t)BIO_get_data(b); }

static int sw_bio_retry(int e)
{
    return e == EINTR || e == EAGAIN || e == EWOULDBLOCK || e == EINPROGRESS || e == EALREADY;
}

static int sw_bio_write(BIO *b, const char *d, int n)
{
    BIO_clear_retry_flags(b);
    ssize_t r = send(sw_bio_fd(b), d, (size_t)n, MSG_NOSIGNAL);
    if (r < 0 && sw_bio_retry(errno)) BIO_set_retry_write(b);
    return (int)r;
}

static int sw_bio_read(BIO *b, char *d, int n)
{
    if (!d) return 0;
    BIO_clear_retry_flags(b);
    ssize_t r = recv(sw_bio_fd(b), d, (size_t)n, 0);
    if (r < 0 && sw_bio_retry(errno)) BIO_set_retry_read(b);
    else if (r == 0) BIO_set_flags(b, BIO_FLAGS_IN_EOF);
    return (int)r;
}

static int sw_bio_puts(BIO *b, const char *s) { return sw_bio_write(b, s, (int)strlen(s)); }

static long sw_bio_ctrl(BIO *b, int cmd, long num, void *ptr)
{
    (void)num;
    switch (cmd) {
    case BIO_C_GET_FD:
        if (ptr) *(int *)ptr = sw_bio_fd(b);
        return sw_bio_fd(b);
    case BIO_CTRL_EOF:   return BIO_test_flags(b, BIO_FLAGS_IN_EOF) != 0;
    case BIO_CTRL_FLUSH: return 1;
    case BIO_CTRL_GET_CLOSE: return BIO_NOCLOSE;
    case BIO_CTRL_SET_CLOSE: return 1;
    default: return 0;
    }
}

static BIO_METHOD *sw_bio_method;
static void sw_bio_method_init(void)
{
    BIO_METHOD *m = BIO_meth_new(BIO_get_new_index() | BIO_TYPE_SOURCE_SINK |
                                 BIO_TYPE_DESCRIPTOR, "smartwire socket");
    if (m && BIO_meth_set_write(m, sw_bio_write) && BIO_meth_set_read(m, sw_bio_read) &&
        BIO_meth_set_puts(m, sw_bio_puts) && BIO_meth_set_ctrl(m, sw_bio_ctrl))
        sw_bio_method = m;
    else if (m)
        BIO_meth_free(m);
}

/* Bind the TLS session to fd. Returns 1, or 0 when OpenSSL is out of
 * memory: the caller must then fail the connect, never fall back to a
 * BIO that can raise SIGPIPE. */
static int sw_ssl_bind_fd(SSL *ssl, int fd)
{
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, sw_bio_method_init);
    if (!sw_bio_method) return 0;
    BIO *b = BIO_new(sw_bio_method);
    if (!b) return 0;
    BIO_set_data(b, (void *)(intptr_t)fd);
    BIO_set_init(b, 1);
    SSL_set_bio(ssl, b, b);
    return 1;
}
#elif !defined(SMARTWIRE_NO_TLS)
/* No MSG_NOSIGNAL (macOS): sw_nosigpipe_fd() gave the socket SO_NOSIGPIPE,
 * so the stock socket BIO cannot raise SIGPIPE. */
static int sw_ssl_bind_fd(SSL *ssl, int fd) { return SSL_set_fd(ssl, fd) == 1; }
#endif

/* Send the 16-byte CancelRequest (int32 16, int32 80877102, pid, key) in
 * PLAINTEXT on a NEW socket, then read that socket to EOF: the server closes
 * it after it applied the cancel (libpq does the same). Only then may the
 * next statement go out; else a late cancel can stop the NEXT statement.
 * NPS has no TLS cancel, so on a TLS session the key goes in the clear: an
 * observer can cancel statements of this session but read no data. Touches
 * only fields that never change after login. Returns 0 or -1 with err. */
static int sw_cancel_request(const smartwire_conn *c, char *err, size_t errlen)
{
    if (!c->have_key) {
        snprintf(err, errlen, "the server sent no cancel key (BackendKeyData), "
                 "so the statement cannot be cancelled");
        return -1;
    }
    long long until = sw_now_ms() + sw_cancel_io_ms;
    int fd = socket(c->peer.ss_family, SOCK_STREAM, 0);
    if (fd < 0) { snprintf(err, errlen, "cancel socket: %s", strerror(errno)); return -1; }
    sw_nosigpipe_fd(fd);
    int fl = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    const char *step = "connect";
    if (connect(fd, (const struct sockaddr *)&c->peer, c->peerlen) < 0) {
        if (errno != EINPROGRESS || sw_poll_until(fd, POLLOUT, until)) goto fail;
        int soerr = 0; socklen_t sl = sizeof soerr;
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &sl) || soerr) {
            errno = soerr ? soerr : errno;
            goto fail;
        }
    }
    unsigned char m[16];
    put_i32(m, 16); put_i32(m + 4, 80877102); put_i32(m + 8, c->be_pid); put_i32(m + 12, c->be_key);
    step = "write";
    for (size_t off = 0; off < sizeof m; ) {
        ssize_t w = send(fd, m + off, sizeof m - off, SW_SEND_FLAGS);
        if (w > 0) { off += (size_t)w; continue; }
        if (w < 0 && errno == EINTR) continue;
        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && !sw_poll_until(fd, POLLOUT, until)) continue;
        goto fail;
    }
    step = "wait for the server to close the cancel socket";
    for (;;) {
        unsigned char b[64];
        ssize_t r = read(fd, b, sizeof b);
        if (r == 0) break;                         /* EOF: the cancel is applied */
        if (r > 0 || (r < 0 && errno == EINTR)) continue;
        if (r < 0 && errno == ECONNRESET) break;   /* closed as well */
        if (r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && !sw_poll_until(fd, POLLIN, until)) continue;
        goto fail;
    }
    close(fd);
    return 0;
fail:
    snprintf(err, errlen, "cancel request (%s) failed within %d ms: %s", step,
             sw_cancel_io_ms, errno ? strerror(errno) : "timed out");
    close(fd);
    return -1;
}

/* The clock of cancel_cv: CLOCK_MONOTONIC where the platform can set it
 * (a wall-clock jump must not stretch or cut the wait). */
#ifdef __APPLE__
#define SW_CV_CLOCK CLOCK_REALTIME
#else
#define SW_CV_CLOCK CLOCK_MONOTONIC
#endif

/* With cancel_mu held: wait until cond() is false or ms have passed. */
static void sw_cv_wait_ms(smartwire_conn *c, int (*cond)(const smartwire_conn *), int ms)
{
    struct timespec until;
    clock_gettime(SW_CV_CLOCK, &until);
    until.tv_sec += ms / 1000;
    until.tv_nsec += (long)(ms % 1000) * 1000000L;
    if (until.tv_nsec >= 1000000000L) { until.tv_sec++; until.tv_nsec -= 1000000000L; }
    while (cond(c) && pthread_cond_timedwait(&c->cancel_cv, &c->cancel_mu, &until) == 0) {}
}
static int sw_has_inflight(const smartwire_conn *c) { return c->cancel_inflight > 0; }
static void sw_wait_inflight(smartwire_conn *c, int ms) { sw_cv_wait_ms(c, sw_has_inflight, ms); }

/* ---- no cancel after the complete answer (#1065, session-settings 9.10.1) --
 *
 * A CancelRequest that reaches NPS after the 'Z' of a statement, while the
 * session is idle in a transaction, aborts that transaction, and the server
 * sends an extra 'E' and 'Z'. So the library sends a cancel at once only
 * when the reader waits on the server. Else it HOLDS the cancel while the
 * reader takes the bytes that are already in the socket or the TLS buffer.
 * The held cancel goes out at the first of: a probe that finds no byte in
 * sw_late_probe_ms; sw_late_max_bytes read; sw_late_read_ms of reading;
 * sw_late_cap_ms of wall-clock time (the watcher thread, so the bound holds
 * also when the caller does not read). The 'Z' makes the held cancel void. */
static int sw_late_probe_ms = 5;
static long long sw_late_max_bytes = 8LL * 1024 * 1024;
static int sw_late_read_ms = 1000;
static int sw_late_cap_ms = 30000;
static int sw_late_wait_ms = 500;     /* the wait for a late 'E' after a crossed cancel */

/* With cancel_mu held: wait once on cancel_cv, at most ms. */
static void sw_cv_timedwait_ms(smartwire_conn *c, long long ms)
{
    struct timespec until;
    clock_gettime(SW_CV_CLOCK, &until);
    until.tv_sec += (time_t)(ms / 1000);
    until.tv_nsec += (long)(ms % 1000) * 1000000L;
    if (until.tv_nsec >= 1000000000L) { until.tv_sec++; until.tv_nsec -= 1000000000L; }
    (void)pthread_cond_timedwait(&c->cancel_cv, &c->cancel_mu, &until);
}

/* With cancel_mu held, and a statement that runs and has no 'Z' yet: send
 * one CancelRequest. The lock is released for the send, so a slow host
 * never blocks the reader. A send that worked bumps cancel_epoch: the
 * reader then starts its drain deadline. Returns 0 or -1 with why. */
static int sw_cancel_send_locked(smartwire_conn *c, int from_timeout, char *why, size_t whylen)
{
    c->cancel_inflight++;
    pthread_mutex_unlock(&c->cancel_mu);
    int rc = sw_cancel_request(c, why, whylen);
    pthread_mutex_lock(&c->cancel_mu);
    if (rc == 0) {
        if (c->sent_count++ == 0) atomic_store(&c->sent_timeout, from_timeout);
        /* (addendum 4) Only a cancel that really went out counts. */
        atomic_fetch_add(&c->cancel_epoch, 1);
    }
    c->cancel_inflight--;
    pthread_cond_broadcast(&c->cancel_cv);
    return rc;
}

/* With cancel_mu held: send the held cancel, if it is still held and the
 * statement has no 'Z' yet. Only one caller wins the hold, so only one send
 * runs for it. A failed send is a WARNING, and the statement runs on
 * (session-settings 9.9.3). */
static void sw_held_send_locked(smartwire_conn *c)
{
    if (!c->held) return;
    if (!c->stmt_no || c->stmt_answered) {       /* void: nothing to cancel */
        c->held = 0;
        atomic_store(&c->held_flag, 0);
        return;
    }
    int tmo = c->held_timeout;
    c->held = 0;
    atomic_store(&c->held_flag, 0);
    char why[256];
    if (sw_cancel_send_locked(c, tmo, why, sizeof why))
        fprintf(stderr, "smartwire: WARNING - the cancel of the running statement was not "
                        "sent, and the statement runs on: %s\n", why);
}

/* The watcher sends a held cancel at its wall-clock bound. */
static void *sw_watcher_main(void *arg)
{
    smartwire_conn *c = arg;
    pthread_mutex_lock(&c->cancel_mu);
    while (!c->watcher_stop) {
        if (!c->held) { pthread_cond_wait(&c->cancel_cv, &c->cancel_mu); continue; }
        long long left = c->held_cap - sw_now_ms();
        if (left > 0) { sw_cv_timedwait_ms(c, left); continue; }
        sw_held_send_locked(c);
    }
    pthread_mutex_unlock(&c->cancel_mu);
    return NULL;
}

/* With cancel_mu held: hold a cancel for the reader. Returns 0, or -1 when
 * the watcher thread cannot start: the caller then sends at once, so a
 * cancel is never held without its wall-clock bound. */
static int sw_hold_locked(smartwire_conn *c, int from_timeout)
{
    if (!c->watcher_on) {
        if (pthread_create(&c->watcher, NULL, sw_watcher_main, c) != 0) return -1;
        c->watcher_on = 1;
    }
    c->held = 1;
    c->held_timeout = from_timeout;
    c->held_cap = sw_now_ms() + sw_late_cap_ms;
    atomic_store(&c->held_flag, 1);
    pthread_cond_broadcast(&c->cancel_cv);      /* the watcher takes the new bound */
    return 0;
}

/* The reader: an external-table load starts (1) or ends (0) its file send.
 * A cancel that was held before the send started goes out now. */
static void sw_set_ext_loading(smartwire_conn *c, int on)
{
    pthread_mutex_lock(&c->cancel_mu);
    c->ext_loading = on;
    if (on) sw_held_send_locked(c);
    pthread_mutex_unlock(&c->cancel_mu);
}

/* The reader: send the held cancel now. */
static void sw_reader_send_held(smartwire_conn *c)
{
    pthread_mutex_lock(&c->cancel_mu);
    sw_held_send_locked(c);
    pthread_mutex_unlock(&c->cancel_mu);
}

/* The reader has read the 'Z' of the statement: a held cancel is void, and
 * smartwire_cancel() sends nothing more for this statement. */
static void sw_mark_answered(smartwire_conn *c)
{
    pthread_mutex_lock(&c->cancel_mu);
    c->stmt_answered = 1;
    c->held = 0;
    atomic_store(&c->held_flag, 0);
    pthread_mutex_unlock(&c->cancel_mu);
    if (c->q) c->q->late_since = 0;
}

/* (#188) The deadlines of a running statement, checked before every read
 * with the clock only (no system call):
 * - a cancel that was really sent (by smartwire_cancel(), the reader or the
 *   watcher) starts the drain deadline;
 * - (#1065) the timeout HOLDS its cancel; sw_wait_io() sends it when the
 *   reader finds no byte, and this function sends it at the byte bound and
 *   the read-time bound;
 * - (F2 addendum 4) a cancel can be LOST (sent before the backend started
 *   the query, or ignored). Then the query runs on. So at HALF the drain
 *   deadline without 'Z', the CancelRequest goes out once more; the socket
 *   is closed only at the full deadline (NPS 7.2 restarts on a close under
 *   a running query, so that is the last resort).
 * Rows that keep coming do not move the deadline. Returns 0, or -1 with
 * c->err set when the drain failed (the caller then closes). */
static int sw_check_deadlines(smartwire_conn *c)
{
    sw_qstate *q = c->q;
    if (!q) return 0;
    long long now = sw_now_ms();
    int want_timeout = !q->drain_at && !q->tmo_fired && q->timeout_at && now >= q->timeout_at;
    int want_signal = atomic_load(&c->cancel_req) != 0;
    if (want_timeout || want_signal) {
        if (want_timeout) q->tmo_fired = 1;
        pthread_mutex_lock(&c->cancel_mu);
        atomic_store(&c->cancel_req, 0);
        if (c->stmt_no && !c->stmt_answered && !c->held && sw_hold_locked(c, want_timeout && !want_signal)) {
            /* No watcher thread: send at once, never hold without a bound. */
            char why[256];
            if (sw_cancel_send_locked(c, want_timeout && !want_signal, why, sizeof why))
                fprintf(stderr, "smartwire: WARNING - the cancel of the running statement "
                                "was not sent, and the statement runs on: %s\n", why);
        }
        pthread_mutex_unlock(&c->cancel_mu);
        now = sw_now_ms();
    }
    if (atomic_load(&c->held_flag)) {
        if (!q->late_since) { q->late_since = now; q->late_bytes = 0; }
        if (q->late_bytes >= sw_late_max_bytes || now - q->late_since >= sw_late_read_ms) {
            sw_reader_send_held(c);
            now = sw_now_ms();
        }
    }
    if (!q->drain_at && atomic_load(&c->cancel_epoch) != q->start_epoch) {
        q->cancel_sent = 1;
        if (q->tmo_fired && atomic_load(&c->sent_timeout)) q->timed_out = 1;
        else q->user_cancelled = 1;
        q->drain_at = now + sw_drain_ms;
    }
    if (q->drain_at && !q->resent && now >= q->drain_at - sw_drain_ms / 2) {
        char why[256];
        q->resent = 1;
        /* This cancel can also cross the end of the answer: the end of the
         * statement then looks for the late 'E' (#1065). */
        if (sw_cancel_request(c, why, sizeof why) == 0) q->cancel_sent = 1;
        now = sw_now_ms();
    }
    if (q->drain_at && now >= q->drain_at) {
        nz_set_err(c, "%s, and the server did not end the statement within "
                      "%d ms (two cancel requests sent)", c->ext_load_failed ?
                      "the load failed on the client (ERROR frame sent)" :
                      q->timed_out ?
                      "the statement timed out and was cancelled" :
                      "the statement was cancelled", sw_drain_ms);
        return -1;
    }
    return 0;
}

/* Wait until the socket has data (ev = POLLIN) or room (POLLOUT). In a
 * statement: wait in steps of at most 200 ms and run the deadlines between
 * them (that is how a smartwire_cancel() from another thread is seen).
 * Outside a statement: wait at most io_timeout_ms (0 = no limit).
 * (#1065) The caller comes here only after a read found no byte. With a
 * held cancel, the first step is the probe: sw_late_probe_ms without a
 * byte sends the cancel. poll() takes no byte, so a probe (also one that a
 * signal interrupts) never loses or reorders data. While the reader sleeps
 * in poll(), sock_waiting tells smartwire_cancel() to send at once. */
static int sw_wait_io(smartwire_conn *c, short ev)
{
    if (c->fd < 0) { nz_set_err(c, "connection closed"); return -1; }
    sw_qstate *q = c->q;
    if (!q) {
        struct pollfd p = { c->fd, ev, 0 };
        for (;;) {
            int r = poll(&p, 1, c->io_timeout_ms > 0 ? c->io_timeout_ms : -1);
            if (r > 0) return 0;
            if (r == 0) { nz_set_err(c, "read timed out after %d ms", c->io_timeout_ms); return -1; }
            if (errno != EINTR) { nz_set_err(c, "poll: %s", strerror(errno)); return -1; }
        }
    }
    long long wait_start = sw_now_ms();          /* (#816) for q->idle_ms */
    int waited = 0;                              /* a poll() of this call found no data */
    for (;;) {
        if (sw_check_deadlines(c)) return -1;
        long long now = sw_now_ms();
        if (atomic_load(&c->held_flag)) {
            if (!waited) {
                long long pend = now + sw_late_probe_ms;
                int pr = 0;
                for (long long left = sw_late_probe_ms; left > 0; left = pend - sw_now_ms()) {
                    struct pollfd pp = { c->fd, ev, 0 };
                    pr = poll(&pp, 1, (int)left);
                    if (pr > 0) return 0;
                    if (pr < 0 && errno != EINTR) { nz_set_err(c, "poll: %s", strerror(errno)); return -1; }
                }
                waited = 1;
            }
            sw_reader_send_held(c);              /* the reader waits on the server */
            continue;
        }
        long long until = now + 200;
        if (q->drain_at && q->drain_at < until) until = q->drain_at;
        if (q->drain_at && !q->resent && q->drain_at - sw_drain_ms / 2 < until)
            until = q->drain_at - sw_drain_ms / 2;
        if (!q->drain_at && !q->tmo_fired && q->timeout_at && q->timeout_at < until) until = q->timeout_at;
        if (q->idle_ms) {
            if (now >= wait_start + q->idle_ms) {
                nz_set_err(c, "the server sent no data for %d ms (the drain timeout) while the "
                              "library read the rest of a stream that was closed early; the "
                              "library closed the connection. The server may still run the "
                              "statement, and it rolls back an open transaction", q->idle_ms);
                q->idle_expired = 1;
                return -1;
            }
            if (wait_start + q->idle_ms < until) until = wait_start + q->idle_ms;
        }
        if (until < now) until = now;
        /* Under the lock: a smartwire_cancel() either sees sock_waiting and
         * sends at once, or its hold is seen here before the sleep. */
        pthread_mutex_lock(&c->cancel_mu);
        if (c->held) { pthread_mutex_unlock(&c->cancel_mu); continue; }
        c->sock_waiting = 1;
        pthread_mutex_unlock(&c->cancel_mu);
        struct pollfd p = { c->fd, ev, 0 };
        int r = poll(&p, 1, (int)(until - now));
        int perr = errno;
        pthread_mutex_lock(&c->cancel_mu);
        c->sock_waiting = 0;
        pthread_mutex_unlock(&c->cancel_mu);
        if (r > 0) return 0;
        if (r < 0 && perr != EINTR) { nz_set_err(c, "poll: %s", strerror(perr)); return -1; }
        if (r == 0) waited = 1;
    }
}

/* ---- transport (message envelope is BIG-endian) --------------------------- */

/* (#264 review S4) Set only by unity tests: the next raw_write() fails as
 * a dead socket does. Always 0 in the library. */
static int sw_test_fail_write;

static int raw_write(smartwire_conn *c, const void *buf, size_t n)
{
    if (sw_test_fail_write) {
        sw_test_fail_write = 0;
        nz_set_err(c, "write: %s (injected by a test)", strerror(EPIPE));
        return -1;
    }
#ifndef SMARTWIRE_NO_TLS
    if (c->ssl) {
        while (n) {
            int w, e;
            SW_SIGPIPE_BEGIN
            w = SSL_write(c->ssl, buf, (int)n);
            e = w <= 0 ? SSL_get_error(c->ssl, w) : 0;
            SW_SIGPIPE_END
            if (w <= 0) {
                if (e == SSL_ERROR_WANT_WRITE && !sw_wait_io(c, POLLOUT)) continue;
                if (e == SSL_ERROR_WANT_READ && !sw_wait_io(c, POLLIN)) continue;
                if (!*c->err || (e != SSL_ERROR_WANT_WRITE && e != SSL_ERROR_WANT_READ))
                    nz_set_err(c, "SSL_write failed");
                return -1;
            }
            buf = (const char *)buf + w; n -= (size_t)w;
        }
        return 0;
    }
#endif
    while (n) {
        ssize_t w = send(c->fd, buf, n, SW_SEND_FLAGS);
        if (w < 0) {
            if (errno == EINTR) continue;
            if ((errno == EAGAIN || errno == EWOULDBLOCK) && !sw_wait_io(c, POLLOUT)) continue;
            if (errno != EAGAIN && errno != EWOULDBLOCK) nz_set_err(c, "write: %s", strerror(errno));
            return -1;
        }
        buf = (const char *)buf + w; n -= (size_t)w;
    }
    return 0;
}

/* (#188 review) Read first, poll only when no data is there: no extra
 * system call per read. The deadlines are checked with the clock. */
static int read_n(smartwire_conn *c, void *buf, size_t n)
{
#ifndef SMARTWIRE_NO_TLS
    if (c->ssl) {
        while (n) {
            if (sw_check_deadlines(c)) return -1;
            int r = SSL_read(c->ssl, buf, (int)n);
            if (r <= 0) {
                int e = SSL_get_error(c->ssl, r);
                if (e == SSL_ERROR_WANT_READ) { if (sw_wait_io(c, POLLIN)) return -1; continue; }
                if (e == SSL_ERROR_WANT_WRITE) { if (sw_wait_io(c, POLLOUT)) return -1; continue; }
                nz_set_err(c, "SSL_read failed");
                return -1;
            }
            if (c->q && c->q->late_since) c->q->late_bytes += r;   /* (#1065) */
            buf = (char *)buf + r; n -= (size_t)r;
        }
        return 0;
    }
#endif
    while (n) {
        if (sw_check_deadlines(c)) return -1;
        ssize_t r = read(c->fd, buf, n);
        if (r < 0 && errno == EINTR) continue;
        if (r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (sw_wait_io(c, POLLIN)) return -1;
            continue;
        }
        if (r <= 0) { nz_set_err(c, "connection closed mid-message"); return -1; }
        if (c->q && c->q->late_since) c->q->late_bytes += r;       /* (#1065) */
        buf = (char *)buf + r; n -= (size_t)r;
    }
    return 0;
}

static int read_byte(smartwire_conn *c)
{
    unsigned char b;
    return read_n(c, &b, 1) ? -1 : (int)b;
}

static int read_i32(smartwire_conn *c, int32_t *out)
{
    unsigned char b[4];
    if (read_n(c, b, 4)) return -1;
    *out = (int32_t)(((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) |
                     ((uint32_t)b[2] << 8) | b[3]);
    return 0;
}

/* Read a length-framed body into a malloc'd buffer (caller frees). */
static unsigned char *read_body(smartwire_conn *c, int32_t *len_out)
{
    int32_t len;
    if (read_i32(c, &len) || len < 0) return NULL;
    unsigned char *buf = malloc((size_t)len + 1);
    if (!buf) { nz_set_err(c, "out of memory"); return NULL; }
    if (len && read_n(c, buf, (size_t)len)) { free(buf); return NULL; }
    buf[len] = 0;
    *len_out = len;
    return buf;
}

/* (#273, #287) Read at least 1 and at most n bytes before the absolute time
 * `until` (the sw_now_ms clock). A blocking read on the login socket can wait
 * for ever when a server stays silent, so the socket is non-blocking for this
 * call, and only poll() waits, never longer than `until`. Works with and
 * without TLS. Returns the byte count; 0 when the server closed the
 * connection; -1 at the deadline; -2 on another error (errno set).
 * The deadline is checked BEFORE every read: a server that keeps sending
 * bytes must not hold a caller loop past `until`. */
static ssize_t sw_read_until(smartwire_conn *c, void *buf, size_t n, long long until)
{
    if (sw_now_ms() >= until) { errno = ETIMEDOUT; return -1; }
    int fl = fcntl(c->fd, F_GETFL, 0);
    if (fl < 0) return -2;
    if (!(fl & O_NONBLOCK) && fcntl(c->fd, F_SETFL, fl | O_NONBLOCK) < 0) return -2;
    ssize_t rc;
    for (;;) {
        short ev = POLLIN;
#ifndef SMARTWIRE_NO_TLS
        if (c->ssl) {
            ERR_clear_error();
            errno = 0;
            int r = SSL_read(c->ssl, buf, (int)n);
            if (r > 0) { rc = r; break; }
            int e = SSL_get_error(c->ssl, r);
            if (e == SSL_ERROR_ZERO_RETURN) { rc = 0; break; }
            if (e == SSL_ERROR_WANT_WRITE) ev = POLLOUT;
            else if (e == SSL_ERROR_SYSCALL && (errno == EINTR || errno == EAGAIN ||
                                                errno == EWOULDBLOCK)) {}
            else if (e == SSL_ERROR_SYSCALL && (errno == 0 || errno == ECONNRESET)) { rc = 0; break; }
#ifdef SSL_R_UNEXPECTED_EOF_WHILE_READING
            /* OpenSSL 3 reports a TCP close with no close_notify as
             * SSL_ERROR_SSL with this reason, and errno stays 0. It is a
             * close, not a fault: rc 0 spares the caller a needless cancel
             * and a "read error: Success" text. Clear it from the queue. */
            else if (e == SSL_ERROR_SSL &&
                     ERR_GET_REASON(ERR_peek_error()) == SSL_R_UNEXPECTED_EOF_WHILE_READING) {
                ERR_clear_error();
                rc = 0;
                break;
            }
#endif
            else if (e != SSL_ERROR_WANT_READ) { rc = -2; break; }
        } else
#endif
        {
            ssize_t r = read(c->fd, buf, n);
            if (r >= 0) { rc = r; break; }
            if (errno == ECONNRESET) { rc = 0; break; }
            if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) { rc = -2; break; }
        }
        if (sw_poll_until(c->fd, ev, until)) {
            rc = sw_now_ms() >= until ? -1 : -2;
            break;
        }
    }
    int saved = errno;
    if (!(fl & O_NONBLOCK)) fcntl(c->fd, F_SETFL, fl);
    errno = saved;
    return rc;
}

/* (#273) The text after a handshake 'E' comes in three forms (live NPS 7.2
 * and 11.2, byte evidence in #238):
 *   bare:        text up to a NUL, with no length (a bad password, the
 *                refusal of a secure session);
 *   framed:      a 4-byte marker (0x00000000 or 0xFFFFFFFF), an int32
 *                length, the text (a wrong database name, after AUTH_OK);
 *   length-only: an int32 length, the text.
 * The old readers took one form for all: the post-login loop read bare text
 * and gave an EMPTY reason for the framed form (its first byte is the zero
 * marker); the other sites read a length and, on bare text, took four text
 * bytes as a length and blocked. Text never starts with 0x00 or 0xFF (0xFF
 * is never valid UTF-8), and a length always does, so the first byte
 * decides. The reader never reads past the frame, and ONE deadline of
 * sw_hs_error_ms bounds the whole read: a silent server cannot block it. */
static int sw_hs_error_ms = 5000;
static int32_t be32(const unsigned char *p);
#define SW_HS_ERR_MAX 1024                 /* text kept; the rest is not read */
#define SW_HS_ERR_LEN_MAX (1 << 20)        /* a larger length is corrupt */

/* Read exactly n bytes before `until`. Returns 0, or the last
 * sw_read_until() result (0 = closed, -1 = deadline, -2 = error). */
static int sw_read_all_until(smartwire_conn *c, void *buf, size_t n, long long until, size_t *got)
{
    *got = 0;
    while (*got < n) {
        ssize_t r = sw_read_until(c, (char *)buf + *got, n - *got, until);
        if (r <= 0) return r == 0 ? 0 : (int)r;
        *got += (size_t)r;
    }
    return 1;
}

static void sw_read_handshake_error(smartwire_conn *c, char *out, size_t cap)
{
    long long until = sw_now_ms() + sw_hs_error_ms;
    char text[SW_HS_ERR_MAX + 1];
    size_t tl = 0, got;
    int rc = 1;                             /* 1 = whole; 0, -1, -2 as above */
    const char *bad = NULL;
    unsigned char b[4];
    rc = sw_read_all_until(c, b, 1, until, &got);
    if (rc == 1 && b[0] != 0x00 && b[0] != 0xFF) {
        /* bare: one byte at a time, so no byte after the NUL is read */
        text[tl++] = (char)b[0];
        while (tl < SW_HS_ERR_MAX) {
            rc = sw_read_all_until(c, text + tl, 1, until, &got);
            if (rc != 1 || text[tl] == 0) break;
            tl++;
        }
        if (rc == 0) rc = 1;                /* closed after the text: keep it */
    } else if (rc == 1) {
        rc = sw_read_all_until(c, b + 1, 3, until, &got);
        /* b[1..3] hold no data when the read failed: decode only on success. */
        int32_t len = rc == 1 ? be32(b) : 0;
        if (rc == 1 && (len == 0 || len == -1)) {
            /* A marker, then the length; or a length-only text of length 0.
             * The server ends the session after a handshake error, so a
             * close here is the length-0 form: no text. */
            rc = sw_read_all_until(c, b, 4, until, &got);
            if (rc == 0 && got == 0) { len = 0; rc = 1; }
            else if (rc == 1) len = be32(b);
        }
        if (rc == 1 && (len < 0 || len > SW_HS_ERR_LEN_MAX)) {
            bad = "the error message length is out of range";
        } else if (rc == 1 && len > 0) {
            size_t want = (size_t)len < SW_HS_ERR_MAX ? (size_t)len : SW_HS_ERR_MAX;
            rc = sw_read_all_until(c, text, want, until, &got);
            tl = got;
            if (rc == 0) rc = 1;            /* closed inside the text: keep it */
        }
    }
    text[tl] = 0;
    text[strcspn(text, "\r\n")] = 0;      /* the first line; the NUL ends it too */
    size_t n = strlen(text);
    while (n && text[n - 1] == ' ') text[--n] = 0;
    char why[96] = "";
    if (bad) snprintf(why, sizeof why, " (%s)", bad);
    else if (rc == -1)
        snprintf(why, sizeof why, " (the server sent no more within %d ms)", sw_hs_error_ms);
    else if (rc == -2)
        snprintf(why, sizeof why, " (read error: %s)", strerror(errno));
    /* An empty text must still say that the server gave no reason. */
    snprintf(out, cap, "%s%s", n ? text : "the server gave no reason", why);
}

/* An auth step that expects one specific frame byte and gets 'E' instead is
 * being handed the exact reason authentication failed — read the
 * ErrorResponse body and surface it, instead of just printing the frame
 * letter. Live case that motivated this: "GSS auth: expected 'R'
 * continuation, got 'E'" hid "user is pinned to AUTH LOCAL" behind a single
 * letter, costing four rounds of guessing before the real message was found
 * by hand. Any other unexpected byte still falls back to the old
 * frame-letter report — there is no message body to read in that case. */
static void nz_report_unexpected_frame(smartwire_conn *c, const char *step, char expected, int got)
{
    if (got == 'E') {
        char why[SW_HS_ERR_MAX + 128];
        sw_read_handshake_error(c, why, sizeof why);
        nz_set_err(c, "%s: authentication failed: %s (frame 'E')", step, why);
        return;
    }
    nz_set_err(c, "%s: expected '%c', got 0x%02x", step, expected, got);
}

/* wire = [int32 totalLen][payload]; totalLen counts its own 4 bytes */
static int send_msg(smartwire_conn *c, const void *payload, size_t n)
{
    unsigned char hdr[4];
    uint32_t total = (uint32_t)n + 4;
    hdr[0] = (unsigned char)(total >> 24); hdr[1] = (unsigned char)(total >> 16);
    hdr[2] = (unsigned char)(total >> 8);  hdr[3] = (unsigned char)total;
    if (raw_write(c, hdr, 4)) return -1;
    return raw_write(c, payload, n);
}

static void put_i16(unsigned char *p, unsigned v) { p[0] = (unsigned char)(v >> 8); p[1] = (unsigned char)v; }
static void put_i32(unsigned char *p, uint32_t v)
{ p[0] = (unsigned char)(v >> 24); p[1] = (unsigned char)(v >> 16); p[2] = (unsigned char)(v >> 8); p[3] = (unsigned char)v; }

static int expect_n(smartwire_conn *c, const char *step)
{
    int r = read_byte(c);
    if (r == 'N') return 0;
    /* The handshake can be refused mid-stream (bad database name, user not
     * found, etc.) — if the server sent 'E' here, surface its message
     * instead of the frame letter, same as every other auth expect-site. */
    nz_report_unexpected_frame(c, step, 'N', r);
    return -1;
}

/* ---- MD5 (RFC 1321) — login handshake only -------------------------------- */

static void nz_md5(const unsigned char *data, size_t len, unsigned char out[16])
{
    static const uint32_t K[64] = {
        0xd76aa478,0xe8c7b756,0x242070db,0xc1bdceee,0xf57c0faf,0x4787c62a,
        0xa8304613,0xfd469501,0x698098d8,0x8b44f7af,0xffff5bb1,0x895cd7be,
        0x6b901122,0xfd987193,0xa679438e,0x49b40821,0xf61e2562,0xc040b340,
        0x265e5a51,0xe9b6c7aa,0xd62f105d,0x02441453,0xd8a1e681,0xe7d3fbc8,
        0x21e1cde6,0xc33707d6,0xf4d50d87,0x455a14ed,0xa9e3e905,0xfcefa3f8,
        0x676f02d9,0x8d2a4c8a,0xfffa3942,0x8771f681,0x6d9d6122,0xfde5380c,
        0xa4beea44,0x4bdecfa9,0xf6bb4b60,0xbebfbc70,0x289b7ec6,0xeaa127fa,
        0xd4ef3085,0x04881d05,0xd9d4d039,0xe6db99e5,0x1fa27cf8,0xc4ac5665,
        0xf4292244,0x432aff97,0xab9423a7,0xfc93a039,0x655b59c3,0x8f0ccc92,
        0xffeff47d,0x85845dd1,0x6fa87e4f,0xfe2ce6e0,0xa3014314,0x4e0811a1,
        0xf7537e82,0xbd3af235,0x2ad7d2bb,0xeb86d391 };
    static const int S[64] = {
        7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,
        5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,
        4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,
        6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21 };
    size_t total = ((len + 8) / 64 + 1) * 64;
    unsigned char *msg = calloc(1, total);
    memcpy(msg, data, len);
    msg[len] = 0x80;
    uint64_t bits = (uint64_t)len * 8;
    for (int i = 0; i < 8; i++) msg[total - 8 + i] = (unsigned char)(bits >> (8 * i));
    uint32_t h[4] = { 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476 };
    for (size_t off = 0; off < total; off += 64) {
        uint32_t M[16];
        for (int i = 0; i < 16; i++)
            M[i] = (uint32_t)msg[off+i*4] | ((uint32_t)msg[off+i*4+1] << 8) |
                   ((uint32_t)msg[off+i*4+2] << 16) | ((uint32_t)msg[off+i*4+3] << 24);
        uint32_t a = h[0], b = h[1], cc = h[2], d = h[3];
        for (int i = 0; i < 64; i++) {
            uint32_t f; int g;
            if (i < 16)      { f = (b & cc) | (~b & d);   g = i; }
            else if (i < 32) { f = (d & b) | (~d & cc);   g = (5*i + 1) % 16; }
            else if (i < 48) { f = b ^ cc ^ d;            g = (3*i + 5) % 16; }
            else             { f = cc ^ (b | ~d);         g = (7*i) % 16; }
            uint32_t tmp = d; d = cc; cc = b;
            uint32_t x = a + f + K[i] + M[g];
            b = b + ((x << S[i]) | (x >> (32 - S[i])));
            a = tmp;
        }
        h[0] += a; h[1] += b; h[2] += cc; h[3] += d;
    }
    for (int i = 0; i < 4; i++)
        for (int k = 0; k < 4; k++) out[i*4+k] = (unsigned char)(h[i] >> (8*k));
    free(msg);
}

/* ---- SHA-256 (FIPS 180-4) — login handshake only --------------------------- */

static void nz_sha256(const unsigned char *data, size_t len, unsigned char out[32])
{
    static const uint32_t K[64] = {
        0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,
        0x923f82a4,0xab1c5ed5,0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,
        0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,0xe49b69c1,0xefbe4786,
        0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
        0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,
        0x06ca6351,0x14292967,0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,
        0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,0xa2bfe8a1,0xa81a664b,
        0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
        0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,
        0x5b9cca4f,0x682e6ff3,0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,
        0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2 };
#define ROTR(x,n) (((x) >> (n)) | ((x) << (32 - (n))))
    size_t total = ((len + 8) / 64 + 1) * 64;
    unsigned char *msg = calloc(1, total);
    memcpy(msg, data, len);
    msg[len] = 0x80;
    uint64_t bits = (uint64_t)len * 8;
    for (int i = 0; i < 8; i++) msg[total - 1 - i] = (unsigned char)(bits >> (8 * i));
    uint32_t h[8] = { 0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,
                      0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19 };
    for (size_t off = 0; off < total; off += 64) {
        uint32_t w[64];
        for (int i = 0; i < 16; i++)
            w[i] = ((uint32_t)msg[off+i*4] << 24) | ((uint32_t)msg[off+i*4+1] << 16) |
                   ((uint32_t)msg[off+i*4+2] << 8) | msg[off+i*4+3];
        for (int i = 16; i < 64; i++) {
            uint32_t s0 = ROTR(w[i-15],7) ^ ROTR(w[i-15],18) ^ (w[i-15] >> 3);
            uint32_t s1 = ROTR(w[i-2],17) ^ ROTR(w[i-2],19) ^ (w[i-2] >> 10);
            w[i] = w[i-16] + s0 + w[i-7] + s1;
        }
        uint32_t a=h[0],b=h[1],cc=h[2],d=h[3],e=h[4],f=h[5],g=h[6],hh=h[7];
        for (int i = 0; i < 64; i++) {
            uint32_t S1 = ROTR(e,6) ^ ROTR(e,11) ^ ROTR(e,25);
            uint32_t ch = (e & f) ^ (~e & g);
            uint32_t t1 = hh + S1 + ch + K[i] + w[i];
            uint32_t S0 = ROTR(a,2) ^ ROTR(a,13) ^ ROTR(a,22);
            uint32_t mj = (a & b) ^ (a & cc) ^ (b & cc);
            uint32_t t2 = S0 + mj;
            hh=g; g=f; f=e; e=d+t1; d=cc; cc=b; b=a; a=t1+t2;
        }
        h[0]+=a;h[1]+=b;h[2]+=cc;h[3]+=d;h[4]+=e;h[5]+=f;h[6]+=g;h[7]+=hh;
    }
    for (int i = 0; i < 8; i++)
        for (int k = 0; k < 4; k++) out[i*4+k] = (unsigned char)(h[i] >> (24 - 8*k));
    free(msg);
#undef ROTR
}

/* base64 (RFC 4648); caller provides out[ >= 4*ceil(n/3)+1 ] */
static void nz_b64(const unsigned char *in, size_t n, char *out)
{
    static const char T[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t o = 0;
    for (size_t i = 0; i < n; i += 3) {
        uint32_t v = (uint32_t)in[i] << 16;
        if (i + 1 < n) v |= (uint32_t)in[i+1] << 8;
        if (i + 2 < n) v |= in[i+2];
        out[o++] = T[(v >> 18) & 63];
        out[o++] = T[(v >> 12) & 63];
        out[o++] = (i + 1 < n) ? T[(v >> 6) & 63] : '=';
        out[o++] = (i + 2 < n) ? T[v & 63] : '=';
    }
    out[o] = 0;
}

/* ---- growable string buffer ----------------------------------------------- */

typedef struct { char *p; size_t len, cap; } nz_buf;

static int buf_put(nz_buf *b, const void *data, size_t n)
{
    if (b->len + n + 1 > b->cap) {
        size_t cap = b->cap ? b->cap * 2 : 256;
        while (cap < b->len + n + 1) cap *= 2;
        char *np = realloc(b->p, cap);
        if (!np) return -1;
        b->p = np; b->cap = cap;
    }
    memcpy(b->p + b->len, data, n);
    b->len += n;
    b->p[b->len] = 0;
    return 0;
}
static int buf_putc(nz_buf *b, char ch) { return buf_put(b, &ch, 1); }
static int buf_puts(nz_buf *b, const char *s) { return buf_put(b, s, strlen(s)); }

/* Append one Unicode code point as UTF-8. */
static int buf_put_cp(nz_buf *b, uint32_t cp)
{
    char t[4];
    if (cp < 0x80) { t[0] = (char)cp; return buf_put(b, t, 1); }
    if (cp < 0x800) {
        t[0] = (char)(0xC0 | (cp >> 6)); t[1] = (char)(0x80 | (cp & 0x3F));
        return buf_put(b, t, 2);
    }
    t[0] = (char)(0xE0 | (cp >> 12));
    t[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
    t[2] = (char)(0x80 | (cp & 0x3F));
    return buf_put(b, t, 3);
}

/*
 * LATIN9 (ISO 8859-15) bytes → UTF-8. Netezza stores CHAR/VARCHAR in
 * LATIN9 on disk and serves them so inside dbos tuples regardless of the
 * session nz_encoding. LATIN9 == LATIN1 (code points map 1:1 to Unicode)
 * except EIGHT positions.
 */
static int latin9_utf8(nz_buf *b, const unsigned char *p, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        uint32_t cp;
        switch (p[i]) {
        case 0xA4: cp = 0x20AC; break; /* € */
        case 0xA6: cp = 0x0160; break; /* Š */
        case 0xA8: cp = 0x0161; break; /* š */
        case 0xB4: cp = 0x017D; break; /* Ž */
        case 0xB8: cp = 0x017E; break; /* ž */
        case 0xBC: cp = 0x0152; break; /* Œ */
        case 0xBD: cp = 0x0153; break; /* œ */
        case 0xBE: cp = 0x0178; break; /* Ÿ */
        default:   cp = p[i];          /* LATIN1 == first 256 code points */
        }
        if (buf_put_cp(b, cp)) return -1;
    }
    return 0;
}

/* (#948) LATIN1 (ISO 8859-1) bytes -> UTF-8: each byte is the code point of
 * the same value. */
static int latin1_utf8(nz_buf *b, const unsigned char *p, size_t n)
{
    for (size_t i = 0; i < n; i++)
        if (buf_put_cp(b, p[i])) return -1;
    return 0;
}

/* (#948) The offset of the first byte of p[0..n) that does not start a
 * valid UTF-8 sequence (RFC 3629: no overlong form, no surrogate, nothing
 * above U+10FFFF), or n when all of p is valid. */
static size_t sw_utf8_bad_at(const unsigned char *p, size_t n)
{
    size_t i = 0;
    while (i < n) {
        unsigned char c0 = p[i];
        size_t k;
        unsigned char lo = 0x80, hi = 0xBF;   /* range of the second byte */
        if (c0 < 0x80) { i++; continue; }
        else if (c0 >= 0xC2 && c0 <= 0xDF) k = 1;
        else if (c0 == 0xE0) { k = 2; lo = 0xA0; }
        else if (c0 >= 0xE1 && c0 <= 0xEC) k = 2;
        else if (c0 == 0xED) { k = 2; hi = 0x9F; }   /* no surrogates */
        else if (c0 >= 0xEE && c0 <= 0xEF) k = 2;
        else if (c0 == 0xF0) { k = 3; lo = 0x90; }
        else if (c0 >= 0xF1 && c0 <= 0xF3) k = 3;
        else if (c0 == 0xF4) { k = 3; hi = 0x8F; }   /* max U+10FFFF */
        else return i;                    /* 0x80..0xC1, 0xF5..0xFF */
        if (n - i <= k) return i;         /* the sequence is cut short */
        if (p[i + 1] < lo || p[i + 1] > hi) return i;
        for (size_t j = 2; j <= k; j++)
            if (p[i + j] < 0x80 || p[i + j] > 0xBF) return i;
        i += k + 1;
    }
    return n;
}

/* (#948) Copy s into out (cap bytes with the NUL), cut on a UTF-8
 * character boundary: a cut inside a character would put invalid UTF-8
 * into an error text that the caller may decode strictly. */
static void sw_utf8_cut(char *out, size_t cap, const char *s)
{
    size_t n = strlen(s);
    if (n >= cap) {
        n = cap - 1;
        while (n && ((unsigned char)s[n] & 0xC0) == 0x80) n--;   /* s[n] starts a char */
    }
    memcpy(out, s, n);
    out[n] = 0;
}

/* (#948) ASCII case-blind compare of two NUL-ended strings. strcasecmp()
 * follows the C locale of the host program: in a Turkish locale "I" and
 * "i" do not match, so "UTF8" could fail there. */
static int sw_ascii_ieq(const char *a, const char *b)
{
    for (;; a++, b++) {
        unsigned char x = (unsigned char)*a, y = (unsigned char)*b;
        if (x >= 'A' && x <= 'Z') x = (unsigned char)(x + 32);
        if (y >= 'A' && y <= 'Z') y = (unsigned char)(y + 32);
        if (x != y) return 0;
        if (!x) return 1;
    }
}

/* (#948) The decode of the bytes of one CHAR or VARCHAR value with the
 * descriptor's char_varchar_encoding. Returns 0, -1 on no memory, or
 * DBOS_ENC with d->bad_off and d->bad_byte set when the bytes are not valid
 * UTF-8 under utf8. The value must never pass with the bad bytes in it: a
 * caller would see wrong text, or a later conversion would make a
 * replacement character of it with no error. */
#define DBOS_ENC (-3)
static int sw_char_decode(nz_dbos *d, nz_buf *b, const unsigned char *p, size_t n)
{
    switch (d->cv_enc) {
    case SW_ENC_LATIN1: return latin1_utf8(b, p, n);
    case SW_ENC_UTF8: {
        size_t at = sw_utf8_bad_at(p, n);
        if (at < n) {
            d->bad_off = at;
            d->bad_byte = p[at];
            return DBOS_ENC;
        }
        return n ? buf_put(b, p, n) : 0;
    }
    default: return latin9_utf8(b, p, n);
    }
}

/* (#1005) The check of a value that the server always sends as UTF-8
 * (NCHAR, NVARCHAR, JSON, JSONB, JSONPATH, a type this library does not
 * know, a text-format
 * row). Returns 0, or DBOS_NUTF8 with d->bad_off and d->bad_byte set. A
 * separate code from DBOS_ENC, because the error text must not send the
 * caller to char_varchar_encoding: that option has no effect on these
 * types. */
#define DBOS_NUTF8 (-4)
static int sw_utf8_strict(nz_dbos *d, const unsigned char *p, size_t n)
{
    size_t at = sw_utf8_bad_at(p, n);
    if (at == n) return 0;
    d->bad_off = at;
    d->bad_byte = p[at];
    return DBOS_NUTF8;
}

/* (#1063, session-settings 9.11) The decode of one JSON, JSONB or JSONPATH
 * value. NPS 11.2 has no fixed wire encoding for these types: it sends the
 * value in LATIN9 when every character exists in LATIN9, and else the UTF-8
 * bytes of the whole value. The wire has no marker. So under auto: valid
 * UTF-8 is taken as UTF-8, and every other value is LATIN9 (that decode
 * cannot fail). Auto never gives 22021. utf8 and latin9 force one decode;
 * under utf8 a bad byte is DBOS_NUTF8. Returns 0, -1 on no memory, or
 * DBOS_NUTF8 with bad_off and bad_byte set. */
static int sw_json_decode(int json_enc, nz_buf *b, const unsigned char *p, size_t n,
                          size_t *bad_off, int *bad_byte)
{
    if (json_enc != SW_JSON_LATIN9) {
        size_t at = sw_utf8_bad_at(p, n);
        if (at == n) return n ? buf_put(b, p, n) : 0;
        if (json_enc == SW_JSON_UTF8) {
            *bad_off = at;
            *bad_byte = p[at];
            return DBOS_NUTF8;
        }
    }
    return latin9_utf8(b, p, n);
}

/* (#1005) The type phrase for the error text of a DBOS_NUTF8 result. */
static const char *sw_ntype_phrase(int ftype)
{
    switch (ftype) {
    case T_NCHAR:    return "an NCHAR value";
    case T_NVARCHAR: return "an NVARCHAR value";
    case T_JSON:     return "a JSON value";
    case T_JSONB:    return "a JSONB value";
    case T_JSONPATH: return "a JSONPATH value";
    default:         return "a value of an unknown type";
    }
}

/* ---- Julian date helpers (PostgreSQL's date2j/j2date) ---------------------- */
/* C's integer division truncates toward zero — exactly what these need.    */

static long date2j(long y, long m, long d)
{
    long m12 = (m - 14) / 12;
    return 1461L*(y + 4800 + m12)/4 + 367L*(m - 2 - 12*m12)/12
         - 3L*((y + 4900 + m12)/100)/4 + d - 32075;
}
static void j2date(long jd, long *y, long *m, long *d)
{
    long l = jd + 68569;
    long n = 4*l/146097; l -= (146097*n + 3)/4;
    long i = 4000*(l + 1)/1461001; l += 31 - 1461*i/4;
    long j = 80*l/2447; *d = l - 2447*j/80; l = j/11;
    *m = j + 2 - 12*l; *y = 100*(n - 49) + i + l;
}

static void fmt_time_us(nz_buf *b, long long us)
{
    long long s = us / 1000000, frac = us % 1000000;
    char t[64];
    snprintf(t, sizeof t, "%02lld:%02lld:%02lld", s/3600, (s%3600)/60, s%60);
    buf_puts(b, t);
    if (frac) {
        snprintf(t, sizeof t, "%06lld", frac);
        size_t e = strlen(t);
        while (e && t[e-1] == '0') t[--e] = 0;
        buf_putc(b, '.');
        buf_puts(b, t);
    }
}

/* ---- little-endian reads from a dbos record -------------------------------- */

static uint16_t le16(const unsigned char *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static int32_t  le32(const unsigned char *p)
{ return (int32_t)((uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24)); }
static int64_t  le64(const unsigned char *p)
{
    uint64_t v = 0;
    for (int i = 7; i >= 0; i--) v = (v << 8) | p[i];
    return (int64_t)v;
}
static int32_t be32(const unsigned char *p)
{ return (int32_t)(((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3]); }

/* ---- dbos descriptor + tuple decode ----------------------------------------
 * DBOS is the appliance's storage/execution engine. Real table scans do NOT
 * use the PG-style 'D' row format — they stream engine tuples: LITTLE-endian
 * records, fixed fields at byte offsets, varying fields after
 * fixed_fields_size each prefixed with an LE u16 that INCLUDES its own two
 * bytes (padded to even length), null bitmap at record offset 2 (bit k =
 * PHYSICAL field k, LSB-first per byte). CHAR/VARCHAR carry the STORED
 * encoding (LATIN9); N-types and JSON are UTF-8.
 */

static void dbos_free(nz_dbos *d)
{
    free(d->ftype); free(d->fsize); free(d->foffset); free(d->fphys); free(d->ffixed);
    memset(d, 0, sizeof *d);
}

static int dbos_parse(nz_dbos *d, const unsigned char *b, int32_t len)
{
    dbos_free(d);
    /* The descriptor arrives from the wire: validate before trusting.
     * 36-byte header + 36 bytes per field must fit in the body, and a
     * negative/absurd field count would drive the mallocs below. */
    if (len < 36) return -1;
    d->nulls_allowed = be32(b + 4);
    d->fixed_fields_size = be32(b + 24);
    d->num_fields = be32(b + 32);
    int n = d->num_fields;
    if (n < 0 || n > 4096 || (int64_t)36 + (int64_t)36 * n > (int64_t)len) return -1;
    d->ftype = malloc(sizeof(int32_t) * n); d->fsize = malloc(sizeof(int32_t) * n);
    d->foffset = malloc(sizeof(int32_t) * n); d->fphys = malloc(sizeof(int32_t) * n);
    d->ffixed = malloc(sizeof(int32_t) * n);
    if (!d->ftype || !d->fsize || !d->foffset || !d->fphys || !d->ffixed) return -1;
    const unsigned char *p = b + 36;
    for (int i = 0; i < n; i++, p += 36) {
        d->ftype[i] = be32(p); d->fsize[i] = be32(p + 4);
        /* #56: a Netezza row holds at most 64 KiB; the size drives the
         * CHAR padding loops in the decoder. */
        if (d->fsize[i] < 0 || d->fsize[i] > 65536) return -1;
        d->foffset[i] = be32(p + 12); d->fphys[i] = be32(p + 16);
        d->ffixed[i] = be32(p + 28) != 0;
    }
    /* trailing DateStyle/EuroDates/DBcharset/EnableTime24 — skipped */
    return 0;
}

/* (#36) True when [pos, pos+k) lies inside a record of rlen bytes. Written
 * without pos + k so a wire-supplied offset near SIZE_MAX cannot wrap. */
static int rec_has(size_t rlen, size_t pos, size_t k)
{
    return pos <= rlen && k <= rlen - pos;
}

/* Byte offset of field i inside the record, or -1 when an offset or a
 * varying length from the wire points outside the rlen bytes received. */
static long dbos_field_pos(const nz_dbos *d, const unsigned char *rec,
                           size_t rlen, int i)
{
    if (d->ffixed[i]) {
        if (d->foffset[i] < 0 || (size_t)d->foffset[i] > rlen) return -1;
        return (long)d->foffset[i];
    }
    if (d->fixed_fields_size < 0 || d->foffset[i] < 0) return -1;
    size_t p = (size_t)d->fixed_fields_size;
    for (int32_t v = 0; v < d->foffset[i]; v++) {  /* offset = varying INDEX */
        if (!rec_has(rlen, p, 2)) return -1;
        uint16_t len = le16(rec + p);
        /* The length counts its own two bytes, so a value below 2 is corrupt;
         * accepting 0 would also let this loop spin without advancing. */
        if (len < 2) return -1;
        p += (len % 2 == 0) ? len : len + 1u;      /* records pad to even */
    }
    if (p > rlen) return -1;
    return (long)p;
}

/* (#308) The shortest text that reads back as the same number. A fixed
 * "%.15g" (double) or "%g" (float) cut digits, so the value read back as a
 * different number with no error. Try 1 digit, 2 digits, ... up to `maxp`
 * (17 for a double, 9 for a float: the most that can ever be needed) and
 * stop at the first text that converts back exactly. 0.1 stays "0.1".
 * For a float, the test converts back with strtof, so the value is judged as
 * a float. NaN and infinity have no number to compare: they keep "%g". */
static void sw_fmt_real_c(char *t, size_t cap, double v, int maxp)
{
    if (v - v != 0) {                   /* NaN or infinity: no libm needed */
        snprintf(t, cap, "%g", v);
        return;
    }
    for (int p = 1; p <= maxp; p++) {
        snprintf(t, cap, "%.*g", p, v);
        if (maxp == 9 ? strtof(t, NULL) == (float)v : strtod(t, NULL) == v) return;
    }
}

/* A host with a comma locale would write "0,1", and strtod would read it the
 * same way. The library never calls setlocale(), but its host may, so format
 * in the C locale for this call only (per thread). */
static void sw_fmt_real(char *t, size_t cap, double v, int maxp)
{
    locale_t cl = newlocale(LC_NUMERIC_MASK, "C", (locale_t)0);
    locale_t old = cl ? uselocale(cl) : (locale_t)0;
    sw_fmt_real_c(t, cap, v, maxp);
    if (cl) { uselocale(old); freelocale(cl); }
}

/* Decode one field into buf; returns 0, -1 on OOM, DBOS_RANGE when the
 * field does not fit inside the rlen bytes of the record (#36), or DBOS_ENC
 * when CHAR or VARCHAR bytes are not valid in char_varchar_encoding (#948). */
#define DBOS_RANGE (-2)
static int dbos_decode_field(nz_dbos *d, const unsigned char *rec,
                             size_t rlen, int i, nz_buf *b)
{
    long fpos = dbos_field_pos(d, rec, rlen, i);
    if (fpos < 0) return DBOS_RANGE;
    size_t pos = (size_t)fpos;
    int flen = d->fsize[i];
    char t[128];
    /* Every type reads either a fixed width at pos or a u16-prefixed varying
     * value at pos; check that width BEFORE the switch reads a single byte. */
    size_t need;
    switch (d->ftype[i]) {
    case T_INT1: case T_BOOL: need = 1; break;
    case T_INT2: need = 2; break;
    case T_INT: case T_FLOAT: case T_DATE: need = 4; break;
    case T_INT8: case T_DOUBLE: case T_TIME: case T_TIMESTAMP: need = 8; break;
    case T_INTERVAL: case T_TIMETZ: need = 12; break;
    case T_CHAR:
        if (flen < 0) return DBOS_RANGE;
        need = (size_t)flen; break;
    case T_NUMERIC: {
        int prec = (flen >> 8) & 0x7F;
        need = (size_t)(prec <= 9 ? 1 : prec <= 18 ? 2 : 4) * 4; break;
    }
    default: {                                   /* every u16-prefixed type */
        if (!rec_has(rlen, pos, 2)) return DBOS_RANGE;
        uint16_t raw = le16(rec + pos);
        need = 2 + (raw >= 2 ? (size_t)raw - 2 : 0);
        break;
    }
    }
    if (!rec_has(rlen, pos, need)) return DBOS_RANGE;
    switch (d->ftype[i]) {
    case T_INT1: snprintf(t, sizeof t, "%d", (int)(int8_t)rec[pos]); return buf_puts(b, t);
    case T_INT2: snprintf(t, sizeof t, "%d", (int)(int16_t)le16(rec + pos)); return buf_puts(b, t);
    case T_INT:  snprintf(t, sizeof t, "%d", le32(rec + pos)); return buf_puts(b, t);
    case T_INT8: snprintf(t, sizeof t, "%lld", (long long)le64(rec + pos)); return buf_puts(b, t);
    case T_DOUBLE: {
        double v; uint64_t u = (uint64_t)le64(rec + pos);
        memcpy(&v, &u, 8);
        sw_fmt_real(t, sizeof t, v, 17);
        return buf_puts(b, t);
    }
    case T_FLOAT: {
        float v; uint32_t u = (uint32_t)le32(rec + pos);
        memcpy(&v, &u, 4);
        sw_fmt_real(t, sizeof t, (double)v, 9);
        return buf_puts(b, t);
    }
    case T_BOOL: return buf_puts(b, rec[pos] ? "true" : "false");
    case T_CHAR: return sw_char_decode(d, b, rec + pos, (size_t)flen);  /* fixed width */
    case T_VARCHAR:
    case T_VARFIXEDCHAR: {
        uint16_t raw = le16(rec + pos);          /* length includes itself */
        size_t n = raw >= 2 ? (size_t)raw - 2 : 0; /* wire value < 2 would underflow */
        int derr = sw_char_decode(d, b, rec + pos + 2, n);
        if (derr) return derr;
        /* CHAR stored varying: pad to the declared width. The width counts
         * stored bytes, and the server stores one byte per character. */
        if (d->ftype[i] == T_VARFIXEDCHAR)
            for (size_t k = n; k < (size_t)flen; k++) buf_putc(b, ' ');
        return 0;
    }
    case T_JSON: case T_JSONB: case T_JSONPATH: {    /* (#1063) */
        uint16_t rawn = le16(rec + pos);
        size_t n = rawn >= 2 ? (size_t)rawn - 2 : 0;
        return sw_json_decode(d->json_enc, b, rec + pos + 2, n, &d->bad_off, &d->bad_byte);
    }
    case T_NCHAR:
    case T_NVARCHAR: {
        uint16_t rawn = le16(rec + pos);         /* UTF-8 on the wire */
        size_t n = rawn >= 2 ? (size_t)rawn - 2 : 0;
        /* (#1005) The server sends these types as UTF-8 under every
         * char_varchar_encoding. Bytes that are not valid UTF-8 must fail
         * the statement: copied as they came, they gave the caller invalid
         * text with no error. */
        int uerr = sw_utf8_strict(d, rec + pos + 2, n);
        if (uerr) return uerr;
        if (n && buf_put(b, rec + pos + 2, n)) return -1;
        if (d->ftype[i] == T_NCHAR) {
            /* #376: pad to flen CHARACTERS. Measured on NPS 7.2 and 11.2:
             * the server strips the NCHAR blanks on the wire, and the DBOS
             * size of NCHAR(n) is n, not 4*n. flen/4 padded NCHAR(4) to 1. */
            size_t cps = 0;
            for (size_t k = 0; k < n; k++)
                if ((rec[pos + 2 + k] & 0xC0) != 0x80) cps++;
            for (size_t k = cps; k < (size_t)flen; k++) buf_putc(b, ' ');
        }
        return 0;
    }
    case T_BINARY: case T_VARBINARY: case T_GEOMETRY: {
        uint16_t rawb = le16(rec + pos);         /* raw bytes, unmodified */
        size_t n = rawb >= 2 ? (size_t)rawb - 2 : 0;
        return buf_put(b, rec + pos + 2, n);
    }
    case T_DATE: {
        long y, m, dd;
        j2date(le32(rec + pos) + date2j(2000, 1, 1), &y, &m, &dd);
        /* #493: j2date returns the astronomical year (0 = 1 BC, -43 = 44 BC).
         * The server prints "yyyy-mm-dd BC"; "%04ld" gave "-043" and "0000",
         * which no parser reads and which lost the era. */
        if (y > 0) snprintf(t, sizeof t, "%04ld-%02ld-%02ld", y, m, dd);
        else snprintf(t, sizeof t, "%04ld-%02ld-%02ld BC", 1 - y, m, dd);
        return buf_puts(b, t);
    }
    case T_TIME: fmt_time_us(b, le64(rec + pos)); return 0;
    case T_TIMESTAMP: {
        long long us = le64(rec + pos);
        long long days = us / 86400000000LL, rem = us % 86400000000LL;
        if (rem < 0) { rem += 86400000000LL; days--; }
        long y, m, dd;
        j2date((long)days + date2j(2000, 1, 1), &y, &m, &dd);
        /* #493: BC years print as 1 - y, with the era after the time. */
        snprintf(t, sizeof t, "%04ld-%02ld-%02ld ", y > 0 ? y : 1 - y, m, dd);
        buf_puts(b, t);
        fmt_time_us(b, rem);
        if (y <= 0) buf_puts(b, " BC");
        return 0;
    }
    case T_INTERVAL: {
        long long us = le64(rec + pos);
        int32_t months = le32(rec + pos + 8);
        /* #493: write each part with its own sign, as the server does
         * ("-1 year -2 days -00:00:01"). The old code printed the absolute
         * value of the time part, so a negative interval changed value. It
         * also wrote "1 years" and "1 mons"; the server writes the singular. */
        int y = months / 12, mo = months % 12;
        long long days = us / 86400000000LL, rem = us % 86400000000LL;
        int any = 0;
        if (y) { snprintf(t, sizeof t, "%d %s", y, (y == 1 || y == -1) ? "year" : "years"); buf_puts(b, t); any = 1; }
        if (mo) { if (any) buf_putc(b, ' '); snprintf(t, sizeof t, "%d %s", mo, (mo == 1 || mo == -1) ? "mon" : "mons"); buf_puts(b, t); any = 1; }
        if (days) { if (any) buf_putc(b, ' '); snprintf(t, sizeof t, "%lld %s", days, (days == 1 || days == -1) ? "day" : "days"); buf_puts(b, t); any = 1; }
        if (rem || !any) {
            if (any) buf_putc(b, ' ');
            if (rem < 0) buf_putc(b, '-');
            fmt_time_us(b, rem < 0 ? -rem : rem);
        }
        return 0;
    }
    case T_TIMETZ: {
        long long us = le64(rec + pos);
        int32_t zone = le32(rec + pos + 8);  /* west positive */
        fmt_time_us(b, us);
        int za = zone < 0 ? -zone : zone;
        snprintf(t, sizeof t, "%c%02d", zone <= 0 ? '+' : '-', za / 3600);
        buf_puts(b, t);
        if ((za % 3600) / 60) {
            snprintf(t, sizeof t, ":%02d", (za % 3600) / 60);
            buf_puts(b, t);
        }
        return 0;
    }
    case T_NUMERIC: {
        /* size packs precision/scale; value is 1/2/4 LE 32-bit words,
         * MOST significant word first, two's complement. GCC/clang
         * __int128 covers the 4-word case exactly. */
        int prec = (d->fsize[i] >> 8) & 0x7F;
        int scale = d->fsize[i] & 0xFF;
        int words = prec <= 9 ? 1 : prec <= 18 ? 2 : 4;
        __int128 acc = 0;
        for (int w = 0; w < words; w++) {
            uint32_t word = (uint32_t)le32(rec + pos + w * 4);
            if (w == 0) acc = (int32_t)word;             /* sign-extend MSW */
            else        acc = (acc << 32) | word;
        }
        /* render decimal with scale */
        int neg = acc < 0;
        unsigned __int128 a = neg ? (unsigned __int128)(-acc) : (unsigned __int128)acc;
        /* scale comes from the wire descriptor: NUMERIC scale is at most 38
         * on NPS, and a corrupt value up to 255 would overflow digits[]. */
        if (scale < 0 || scale > 38) return buf_puts(b, "?");
        char digits[64]; int nd = 0;
        do { digits[nd++] = (char)('0' + (int)(a % 10)); a /= 10; } while (a);
        while (nd <= scale) digits[nd++] = '0';          /* 0.xxx padding */
        if (neg) buf_putc(b, '-');
        for (int k = nd - 1; k >= 0; k--) {
            if (k == scale - 1 && scale) buf_putc(b, '.');
            buf_putc(b, digits[k]);
        }
        return 0;
    }
    case T_UNKNOWN: {
        /* (#1033 review) The field type UNKNOWN (18). Measured 2026-12-11
         * on NPS 7.2 and NPS 11.2 in a LATIN9 database: an untyped literal
         * (SELECT 'caf\u00e9' AS X FROM T, also in a subquery or as
         * ''::UNKNOWN) has the type OID 705 (unknown), but its field type
         * is 16 (VARCHAR), and its bytes are in the database encoding (E9
         * for e acute, A4 for the euro sign). A literal with a character
         * outside LATIN9 comes back as NVARCHAR. No query gave field type
         * 18. So the only evidence for the unknown type is the database
         * encoding, and field type 18 decodes like VARCHAR, through
         * char_varchar_encoding, as in the Python driver. */
        uint16_t rawu = le16(rec + pos);
        size_t n = rawu >= 2 ? (size_t)rawu - 2 : 0;
        return sw_char_decode(d, b, rec + pos + 2, n);
    }
    default: {  /* anything unhandled: varying text */
        int n = (int)le16(rec + pos) - 2;
        if (n <= 0) return 0;
        /* (#1005) This text reaches the caller as UTF-8, so it must be
         * UTF-8, as for NVARCHAR. */
        int uerr = sw_utf8_strict(d, rec + pos + 2, (size_t)n);
        if (uerr) return uerr;
        return buf_put(b, rec + pos + 2, (size_t)n);
    }
    }
}

/* ---- result construction ---------------------------------------------------- */

static smartwire_result *result_new(void)
{
    smartwire_result *r = calloc(1, sizeof(smartwire_result));
    if (r) r->update_count = -1;
    return r;
}

/* lens may be NULL: every value then ends at its first NUL (text rows).
 * (#532) A binary value can hold a NUL byte, so the binary-format rows pass
 * the true length of each value. */
static int result_add_row(smartwire_result *r, char **row, size_t *lens)
{
    if (r->nrows == r->cap) {
        int cap = r->cap ? r->cap * 2 : 64;
        char ***nr = realloc(r->rows, sizeof(char **) * (size_t)cap);
        if (!nr) return -1;
        r->rows = nr;
        size_t **nl = realloc(r->lens, sizeof(size_t *) * (size_t)cap);
        if (!nl) return -1;
        r->lens = nl; r->cap = cap;
    }
    r->lens[r->nrows] = lens;
    r->rows[r->nrows++] = row;
    return 0;
}

/* (#816) Free the rows of r and keep its columns and tag: a stream holds one
 * row at a time in the same result. */
static void result_clear_rows(smartwire_result *r)
{
    for (int i = 0; i < r->nrows; i++) {
        for (int c = 0; c < r->ncols; c++) free(r->rows[i][c]);
        free(r->rows[i]);
        free(r->lens[i]);
    }
    r->nrows = 0;
}

void smartwire_result_free(smartwire_result *r)
{
    if (!r) return;
    for (int i = 0; i < r->nrows; i++) {
        for (int c = 0; c < r->ncols; c++) free(r->rows[i][c]);
        free(r->rows[i]);
        free(r->lens[i]);
    }
    free(r->rows);
    free(r->lens);
    for (int c = 0; c < r->ncols; c++) free(r->names[c]);
    free(r->names);
    free(r->oids);
    free(r->tag);
    free(r);
}

int smartwire_ncols(const smartwire_result *r) { return r ? r->ncols : 0; }
int smartwire_nrows(const smartwire_result *r) { return r ? r->nrows : 0; }
/* (#275) Every accessor accepts a NULL handle and an index out of range and
 * returns an error value. Before, they read through the handle at once, so
 * a binding that passed a closed (NULL) handle got a segmentation fault
 * instead of an error (PHP #235: exit code 139). */
const char *smartwire_col_name(const smartwire_result *r, int col)
{
    return r && col >= 0 && col < r->ncols ? r->names[col] : NULL;
}
int smartwire_col_oid(const smartwire_result *r, int col)
{
    return r && col >= 0 && col < r->ncols ? (int)r->oids[col] : -1;
}
const char *smartwire_value(const smartwire_result *r, int row, int col)
{
    return r && row >= 0 && row < r->nrows && col >= 0 && col < r->ncols
           ? r->rows[row][col] : NULL;
}
/* (#532) Byte length of a value, so a caller can read a VARBINARY that holds a
 * NUL byte. -1 for SQL NULL or an index out of range. */
long long smartwire_value_len(const smartwire_result *r, int row, int col)
{
    if (!r || row < 0 || row >= r->nrows || col < 0 || col >= r->ncols ||
        !r->rows[row][col]) return -1;
    return r->lens[row] ? (long long)r->lens[row][col] : (long long)strlen(r->rows[row][col]);
}
/* ---- typed accessors (#981) -------------------------------------------------
 *
 * The values are already the canonical text of each type (the dbos decoder
 * and the text-row path write the same text, #663, #493), so the accessors
 * parse that text strictly. A text that does not convert exactly gives
 * SMARTWIRE_ECONVERT and leaves *out unchanged: a failed read is never a
 * zero.
 */

/* The cell, or NULL with *rc set (EINDEX, or NULL for SQL NULL). */
static const char *sw_cell(const smartwire_result *r, int row, int col, int *rc)
{
    if (!r || row < 0 || row >= r->nrows || col < 0 || col >= r->ncols) {
        *rc = SMARTWIRE_EINDEX;
        return NULL;
    }
    const char *v = r->rows[row][col];
    if (!v) *rc = SMARTWIRE_NULL;
    return v;
}

static int sw_isdigit(char ch) { return ch >= '0' && ch <= '9'; }

/* "[-]digits[.zeros]" in the range of long long. A fraction of zeros
 * ("12.00", a NUMERIC with scale) converts exactly; any other fraction does
 * not. Returns 0 or -1. */
static int sw_parse_int64(const char *s, long long *out)
{
    const char *p = s;
    int neg = *p == '-';
    if (neg) p++;
    if (!sw_isdigit(*p)) return -1;
    unsigned long long v = 0;
    const unsigned long long lim = neg ? (unsigned long long)LLONG_MAX + 1u
                                       : (unsigned long long)LLONG_MAX;
    for (; sw_isdigit(*p); p++) {
        unsigned d = (unsigned)(*p - '0');
        if (v > (lim - d) / 10) return -1;            /* v * 10 + d > lim */
        v = v * 10 + d;
    }
    if (*p == '.') {
        p++;
        if (!sw_isdigit(*p)) return -1;
        while (*p == '0') p++;                        /* a fraction of zeros only */
    }
    if (*p) return -1;
    *out = neg ? (v == (unsigned long long)LLONG_MAX + 1u ? LLONG_MIN : -(long long)v)
               : (long long)v;
    return 0;
}

/* A decimal or exponent number, "nan", "inf" or "-inf", parsed in the C
 * locale (the host program may set a comma locale). Hex forms and blanks
 * are refused: the library never writes them. Returns 0 or -1. */
static int sw_parse_double(const char *s, double *out)
{
    if (!*s || isspace((unsigned char)*s) || strpbrk(s, "xX")) return -1;
    locale_t cl = newlocale(LC_NUMERIC_MASK, "C", (locale_t)0);
    if (!cl) return -1;                    /* no locale object: never guess */
    locale_t old = uselocale(cl);
    errno = 0;
    char *end;
    double v = strtod(s, &end);
    int e = errno;
    uselocale(old);
    freelocale(cl);
    if (end == s || *end) return -1;
    /* ERANGE with a denormal or a zero is an underflow of a real value
     * that the server sent; only an overflow is a failed conversion. */
    if (e == ERANGE && (v == HUGE_VAL || v == -HUGE_VAL)) return -1;
    *out = v;
    return 0;
}

/* n digits (1 <= n <= max) at *pp; returns the value, or -1. */
static long sw_take_digits(const char **pp, int min, int max)
{
    const char *p = *pp;
    long v = 0;
    int n = 0;
    while (sw_isdigit(*p) && n < max) { v = v * 10 + (*p - '0'); p++; n++; }
    if (n < min || sw_isdigit(*p)) return -1;
    *pp = p;
    return v;
}

/* "HH:MM:SS[.f]" at *pp (f: 1 to 6 digits). Returns 0 or -1. */
static int sw_parse_time_part(const char **pp, smartwire_datetime *d)
{
    const char *p = *pp;
    long h = sw_take_digits(&p, 2, 2);
    if (h < 0 || h > 23 || *p++ != ':') return -1;
    long mi = sw_take_digits(&p, 2, 2);
    if (mi < 0 || mi > 59 || *p++ != ':') return -1;
    long s = sw_take_digits(&p, 2, 2);
    if (s < 0 || s > 59) return -1;
    long us = 0;
    if (*p == '.') {
        p++;
        const char *f = p;
        us = sw_take_digits(&p, 1, 6);
        if (us < 0) return -1;
        for (long k = p - f; k < 6; k++) us *= 10;
    }
    d->hour = (int)h; d->minute = (int)mi; d->second = (int)s; d->microsecond = (int)us;
    *pp = p;
    return 0;
}

/* The text of a DATE ("YYYY-MM-DD[ BC]"), a TIMESTAMP ("YYYY-MM-DD
 * HH:MM:SS[.f][ BC]"), a TIME ("HH:MM:SS[.f]") or a TIME WITH TIME ZONE
 * ("HH:MM:SS[.f]+HH[:MM]", the sign east of UTC). Returns 0 or -1. */
static int sw_parse_datetime(const char *s, smartwire_datetime *out)
{
    smartwire_datetime d;
    memset(&d, 0, sizeof d);
    const char *p = s;
    if (sw_isdigit(p[0]) && sw_isdigit(p[1]) && p[2] == ':') {
        if (sw_parse_time_part(&p, &d)) return -1;
        if (*p == '+' || *p == '-') {
            int sign = *p++ == '+' ? 1 : -1;
            long oh = sw_take_digits(&p, 2, 2), om = 0;
            if (oh < 0 || oh > 15) return -1;
            if (*p == ':') {
                p++;
                om = sw_take_digits(&p, 2, 2);
                if (om < 0 || om > 59) return -1;
            }
            d.has_offset = 1;
            d.offset_seconds = sign * (int)(oh * 3600 + om * 60);
        }
    } else {
        long y = sw_take_digits(&p, 4, 9);
        if (y < 1 || *p++ != '-') return -1;
        long mo = sw_take_digits(&p, 2, 2);
        if (mo < 1 || mo > 12 || *p++ != '-') return -1;
        long da = sw_take_digits(&p, 2, 2);
        if (da < 1 || da > 31) return -1;
        if (*p == ' ' && sw_isdigit(p[1])) {
            p++;
            if (sw_parse_time_part(&p, &d)) return -1;
        }
        if (strncmp(p, " BC", 3) == 0) { p += 3; y = 1 - y; }   /* astronomical year */
        d.year = (int)y; d.month = (int)mo; d.day = (int)da;
    }
    if (*p) return -1;
    *out = d;
    return 0;
}

int smartwire_get_int64(const smartwire_result *r, int row, int col, long long *out)
{
    int rc = SMARTWIRE_OK;
    if (!out) return SMARTWIRE_EINDEX;
    const char *v = sw_cell(r, row, col, &rc);
    if (!v) return rc;
    long long x;
    if (sw_parse_int64(v, &x)) return SMARTWIRE_ECONVERT;
    *out = x;
    return SMARTWIRE_OK;
}

int smartwire_get_double(const smartwire_result *r, int row, int col, double *out)
{
    int rc = SMARTWIRE_OK;
    if (!out) return SMARTWIRE_EINDEX;
    const char *v = sw_cell(r, row, col, &rc);
    if (!v) return rc;
    double x;
    if (sw_parse_double(v, &x)) return SMARTWIRE_ECONVERT;
    *out = x;
    return SMARTWIRE_OK;
}

int smartwire_get_bool(const smartwire_result *r, int row, int col, int *out)
{
    int rc = SMARTWIRE_OK;
    if (!out) return SMARTWIRE_EINDEX;
    const char *v = sw_cell(r, row, col, &rc);
    if (!v) return rc;
    /* Both paths write a BOOLEAN as "true" or "false" (#663). */
    if (strcmp(v, "true") == 0) *out = 1;
    else if (strcmp(v, "false") == 0) *out = 0;
    else return SMARTWIRE_ECONVERT;
    return SMARTWIRE_OK;
}

int smartwire_get_numeric(const smartwire_result *r, int row, int col, const char **out)
{
    int rc = SMARTWIRE_OK;
    if (!out) return SMARTWIRE_EINDEX;
    const char *v = sw_cell(r, row, col, &rc);
    if (!v) return rc;
    const char *p = v + (*v == '-');
    if (!sw_isdigit(*p)) return SMARTWIRE_ECONVERT;
    while (sw_isdigit(*p)) p++;
    if (*p == '.') {
        p++;
        if (!sw_isdigit(*p)) return SMARTWIRE_ECONVERT;
        while (sw_isdigit(*p)) p++;
    }
    if (*p) return SMARTWIRE_ECONVERT;
    *out = v;
    return SMARTWIRE_OK;
}

int smartwire_get_bytes(const smartwire_result *r, int row, int col,
                        const unsigned char **out, size_t *len)
{
    int rc = SMARTWIRE_OK;
    if (!out || !len) return SMARTWIRE_EINDEX;
    const char *v = sw_cell(r, row, col, &rc);
    if (!v) return rc;
    *out = (const unsigned char *)v;
    *len = (size_t)smartwire_value_len(r, row, col);
    return SMARTWIRE_OK;
}

int smartwire_get_datetime(const smartwire_result *r, int row, int col,
                           smartwire_datetime *out, size_t out_size)
{
    int rc = SMARTWIRE_OK;
    if (!out || out_size == 0) return SMARTWIRE_EINDEX;
    const char *v = sw_cell(r, row, col, &rc);
    if (!v) return rc;
    smartwire_datetime d;
    if (sw_parse_datetime(v, &d)) return SMARTWIRE_ECONVERT;
    /* Never write past the caller's struct: an older header has a smaller
     * one. */
    memcpy(out, &d, out_size < sizeof d ? out_size : sizeof d);
    return SMARTWIRE_OK;
}

long long smartwire_update_count(const smartwire_conn *c) { return c ? c->update_count : -1; }
const char *smartwire_error(const smartwire_conn *c)
{
    return c ? c->err : "connection handle is NULL (closed or never opened)";
}
const char *smartwire_result_tag(const smartwire_result *r) { return r ? r->tag : NULL; }
long long smartwire_result_update_count(const smartwire_result *r) { return r ? r->update_count : -1; }

int smartwire_transaction_status(const smartwire_conn *c)
{
    if (!c) return SMARTWIRE_TX_IDLE;
    return c->tx_failed ? SMARTWIRE_TX_FAILED
         : c->in_tx     ? SMARTWIRE_TX_ACTIVE : SMARTWIRE_TX_IDLE;
}

/* ---- notices (#153) ---------------------------------------------------------- */

static void notices_clear(smartwire_conn *c)
{
    c->notices_dropped = 0;
    for (int i = 0; i < c->nnotices; i++)
        free(c->notices[(c->notice_start + i) % SW_MAX_NOTICES]);
    c->notice_start = c->nnotices = 0;
    c->notice_bytes = 0;
}

/* Keep the newest SW_MAX_NOTICES: GROOM and long scripts can send thousands,
 * and the caller wants the end of the stream (the plan, the summary). */
static void notice_drop_oldest(smartwire_conn *c)
{
    char *old = c->notices[c->notice_start];
    c->notice_bytes -= strlen(old);
    free(old);
    c->notices[c->notice_start] = NULL;
    c->notice_start = (c->notice_start + 1) % SW_MAX_NOTICES;
    c->nnotices--;
    c->notices_dropped++;
}

/* Bounded by count AND by bytes: a server can send many large notices. */
static void notice_add(smartwire_conn *c, const char *text)
{
    size_t len = strlen(text);
    if (len > SW_MAX_NOTICE_BYTES) len = SW_MAX_NOTICE_BYTES;   /* keep the head */
    char *copy = malloc(len + 1);
    /* Out of memory: the notice is lost. Count it, so that
     * smartwire_notices_dropped() shows that the list is not complete. */
    if (!copy) { c->notices_dropped++; return; }
    memcpy(copy, text, len);
    copy[len] = 0;
    while (c->nnotices && (c->nnotices == SW_MAX_NOTICES ||
                           c->notice_bytes + len > SW_MAX_NOTICE_BYTES))
        notice_drop_oldest(c);
    c->notices[(c->notice_start + c->nnotices++) % SW_MAX_NOTICES] = copy;
    c->notice_bytes += len;
}

int smartwire_notice_count(const smartwire_conn *c) { return c ? c->nnotices : 0; }
int smartwire_notices_dropped(const smartwire_conn *c) { return c ? c->notices_dropped : 0; }

const char *smartwire_notice(const smartwire_conn *c, int i)
{
    if (!c || i < 0 || i >= c->nnotices) return NULL;
    return c->notices[(c->notice_start + i) % SW_MAX_NOTICES];
}

void smartwire_set_notice_callback(smartwire_conn *c, smartwire_notice_fn fn, void *arg)
{
    if (!c) return;
    c->notice_fn = fn;
    c->notice_arg = arg;
}

/* ---- external tables ---------------------------------------------------------
 * The appliance streams table data over THIS socket; the client reads/writes
 * the local file named in the SQL's DATAOBJECT clause.
 */

/* strip a counted NUL terminator + whitespace from a server path string */
static void clean_path(char *s)
{
    char *z = strchr(s, '\0');  /* s is already NUL-terminated by read_body */
    (void)z;
    size_t n = strlen(s);
    while (n && (s[n-1] == ' ' || s[n-1] == '\n' || s[n-1] == '\r')) s[--n] = 0;
}

/*
 * GH #5: confirm a server-supplied external-table path stays inside
 * local_data_dir. Returns 0 when allowed (including when containment is not
 * configured), -1 with c->err set when refused.
 *
 * Compares CANONICAL paths. A prefix test on the raw string is worthless: it
 * passes "/allowed/../etc/passwd", an absolute path, a symlink pointing out,
 * and a sibling directory that merely shares the prefix ("/allowedevil" vs
 * "/allowed"). Canonicalising both sides collapses all of those first, and the
 * comparison appends a '/' to the root so the sibling case cannot slip past.
 *
 * The path often does NOT exist yet (an unload creates it), and realpath()
 * fails on a missing file, so the DIRECTORY is canonicalised and the basename
 * re-attached — the same approach as the JDBC driver's getCanonicalFile().
 */
/* 1 when resolved lies below root. Root gets a '/' appended so a sibling that
 * merely shares the prefix ("/allowedevil" vs "/allowed") cannot pass. */
static int ext_inside(const char *root, const char *resolved)
{
    size_t rlen = strlen(root);
    if (rlen && root[rlen - 1] == '/')         /* root is "/" */
        return strncmp(resolved, root, rlen) == 0;
    return strncmp(resolved, root, rlen) == 0 && resolved[rlen] == '/';
}

/* (#466) A relative name resolves against local_data_dir, not the process
 * working directory: all drivers use the same rule. Returns path unchanged
 * when it is absolute or local_data_dir is unset; a name too long for buf
 * stays relative and the containment check refuses it. */
static const char *ext_rel_to_root(const smartwire_conn *c, const char *path, char *buf, size_t len)
{
    if (!c->local_data_dir || path[0] == '/') return path;
    if (snprintf(buf, len, "%s/%s", c->local_data_dir, path) >= (int)len) return path;
    return buf;
}

static int ext_path_allowed(smartwire_conn *c, const char *path)
{
    if (!c->local_data_dir) return 0;          /* unset: behaviour unchanged */
    char relbuf[PATH_MAX];
    path = ext_rel_to_root(c, path, relbuf, sizeof relbuf);

    char root[PATH_MAX];
    if (!realpath(c->local_data_dir, root)) {
        nz_set_err(c, "external-table containment: local_data_dir \"%s\" cannot "
                   "be resolved: %s", c->local_data_dir, strerror(errno));
        return -1;
    }

    /* split into directory + basename without mutating the caller's string */
    char dirbuf[PATH_MAX], resolved[PATH_MAX];
    const char *slash = strrchr(path, '/');
    const char *base;
    if (slash) {
        size_t dlen = (size_t)(slash - path);
        if (dlen == 0) dlen = 1;               /* "/file" -> dir "/" */
        if (dlen >= sizeof dirbuf) {
            nz_set_err(c, "external-table containment: path too long");
            return -1;
        }
        memcpy(dirbuf, path, dlen);
        dirbuf[dlen] = 0;
        base = slash + 1;
    } else {
        snprintf(dirbuf, sizeof dirbuf, ".");  /* bare filename -> CWD */
        base = path;
    }
    /* "." and ".." as the final component would escape a canonicalised parent,
     * and neither is ever a real data file name. */
    if (!*base || strcmp(base, ".") == 0 || strcmp(base, "..") == 0) {
        nz_set_err(c, "external-table path refused: the server asked for \"%s\", "
                   "whose final component is not a file name", path);
        return -1;
    }
    char dirreal[PATH_MAX];
    if (!realpath(dirbuf, dirreal)) {
        nz_set_err(c, "external-table path refused: the server asked for \"%s\", "
                   "whose directory cannot be resolved: %s", path, strerror(errno));
        return -1;
    }
    if (snprintf(resolved, sizeof resolved, "%s/%s", dirreal, base) >= (int)sizeof resolved) {
        nz_set_err(c, "external-table containment: resolved path too long");
        return -1;
    }

    int inside = ext_inside(root, resolved);
    if (!inside) {
        nz_set_err(c, "external-table path refused: the server asked for \"%s\", "
                   "which resolves to \"%s\", outside the configured "
                   "local_data_dir \"%s\". This is the GH #5 containment check; "
                   "it fires when an appliance (or something impersonating one) "
                   "names a path outside the allowlist.", path, resolved, root);
        return -1;
    }
    return 0;
}

/* (#98) The real path of an open descriptor, or -1 when this platform or
 * host cannot tell (no /proc). Linux: /proc/self/fd/N; macOS: F_GETPATH. */
static int ext_fd_path(int fd, char *out, size_t cap)
{
#if defined(__APPLE__) && defined(F_GETPATH)
    char tmp[PATH_MAX];
    if (cap < PATH_MAX || fcntl(fd, F_GETPATH, tmp) == -1) return -1;
    snprintf(out, cap, "%s", tmp);
    return 0;
#else
    char link[64];
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    ssize_t n = readlink(link, out, cap - 1);
    if (n < 0 || (size_t)n >= cap - 1) return -1;
    out[n] = 0;
    return 0;
#endif
}

/* (#98) Open path relative to a descriptor of the canonical root. Each
 * directory component is opened with O_NOFOLLOW|O_DIRECTORY, so a directory
 * swapped for a symlink after ext_path_allowed() cannot redirect the open
 * outside the root. Returns the fd, or -1 with errno set; *escape is set when
 * the path is not (or no longer) inside the root. */
#ifdef SMARTWIRE_TEST_HOOKS
static void (*sw_test_after_realpath)(void);
#endif
static int ext_open_beneath(const char *root, const char *path, int flags, int *escape)
{
    *escape = 0;
    char dirbuf[PATH_MAX], dirreal[PATH_MAX];
    const char *slash = strrchr(path, '/'), *base;
    if (slash) {
        size_t dlen = (size_t)(slash - path);
        if (dlen == 0) dlen = 1;
        if (dlen >= sizeof dirbuf) { errno = ENAMETOOLONG; return -1; }
        memcpy(dirbuf, path, dlen); dirbuf[dlen] = 0;
        base = slash + 1;
    } else {
        snprintf(dirbuf, sizeof dirbuf, ".");
        base = path;
    }
    if (!*base || strcmp(base, ".") == 0 || strcmp(base, "..") == 0) { *escape = 1; errno = EINVAL; return -1; }
    if (!realpath(dirbuf, dirreal)) {
        /* An intermediate component that no longer resolves is a swap symptom. */
        if (errno == ELOOP) *escape = 1;
        return -1;
    }
#ifdef SMARTWIRE_TEST_HOOKS
    if (sw_test_after_realpath) sw_test_after_realpath();   /* race window, tests only */
#endif
    size_t rlen = strlen(root);
    const char *rel;
    if (strcmp(dirreal, root) == 0) rel = "";
    else if (ext_inside(root, dirreal)) rel = dirreal + (root[rlen - 1] == '/' ? rlen : rlen + 1);
    else { *escape = 1; errno = EACCES; return -1; }

    int dfd = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dfd < 0) return -1;
    char comp[PATH_MAX];
    while (*rel) {
        const char *e = strchr(rel, '/');
        size_t n = e ? (size_t)(e - rel) : strlen(rel);
        if (n >= sizeof comp) { close(dfd); errno = ENAMETOOLONG; return -1; }
        memcpy(comp, rel, n); comp[n] = 0;
        rel += n + (e ? 1 : 0);
        if (n == 0) continue;
        int nfd = openat(dfd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (nfd < 0) {
            int er = errno;
            close(dfd);
            if (er == ELOOP || er == ENOTDIR || er == EMLINK) *escape = 1;
            errno = er;
            return -1;
        }
        close(dfd);
        dfd = nfd;
    }
    int fd = openat(dfd, base, flags, 0666);
    int er = errno;
    close(dfd);
    errno = er;
    return fd;
}

/* (#656) A FIFO with no reader would block the open for ever. Every write
 * open carries O_NONBLOCK: ENXIO then means "no reader", and the driver
 * refuses with a clear error (the statement drains to 'Z'). After the open,
 * O_NONBLOCK is cleared, so the writes block as normal. */
static int ext_no_reader(smartwire_conn *c, const char *path, int *violation)
{
    *violation = 1;
    nz_set_err(c, "external-table write refused: the FIFO \"%s\" has no reader, so the "
               "unload cannot start. Start the reader first (#656).", path);
    errno = ENXIO;
    return -1;
}

static int ext_clear_nonblock(int fd)
{
    int fl = fcntl(fd, F_GETFL);
    if (fl < 0 || fcntl(fd, F_SETFL, fl & ~O_NONBLOCK) < 0) {
        int e = errno; close(fd); errno = e; return -1;
    }
    return fd;
}

/* (#656) Refuse an unload to a file that exists already. The message names
 * the path and the option that allows the replace. */
static void ext_refuse_existing(smartwire_conn *c, const char *path, int *violation)
{
    *violation = 1;
    c->ext_exists = 1;
    nz_set_err(c, "external-table write refused: the file \"%s\" exists already. The driver "
               "does not replace a file unless you set the unload_overwrite option "
               "(smartwire_set_unload_overwrite(conn, 1)) (#656).", path);
}

/* (#656) Open an unload target with no local_data_dir. Default: exclusive
 * create, so an existing file keeps its content and no partial file appears.
 * A FIFO that exists is allowed (no data to lose). replace = 1 restores the
 * #466 truncate. Returns the fd, or -1 (errno kept, or *violation = 1 with
 * c->err set). */
static int ext_open_unload_target(smartwire_conn *c, int dirfd, const char *name,
                                  const char *shown, int replace, int nofollow,
                                  int *violation)
{
    (void)nofollow;   /* (#656) every write target refuses a symlink now */
    /* (#656, coordinator decision) Never follow a symlink, also with
     * unload_overwrite on: a replace may only hit a regular file. O_TRUNC is
     * not in the open: the file is emptied after fstat() shows a regular file. */
    int fd = openat(dirfd, name, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
                    | (replace ? 0 : O_EXCL), 0666);
    if (fd < 0 && errno == ENXIO) return ext_no_reader(c, shown, violation);
    if (fd >= 0 && ext_clear_nonblock(fd) < 0) return -1;
    if (fd < 0 && (errno == ELOOP || errno == EMLINK)) {
        *violation = 1;
        nz_set_err(c, "external-table write refused: \"%s\" is a symbolic link; the "
                   "driver never writes through a link, also with unload_overwrite (#656).",
                   shown);
        errno = ELOOP;
        return -1;
    }
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) != 0) { int e = errno; close(fd); errno = e; return -1; }
        if (S_ISFIFO(st.st_mode)) return fd;
        if (!S_ISREG(st.st_mode)) {
            close(fd);
            *violation = 1;
            nz_set_err(c, "external-table write refused: \"%s\" is not a regular file "
                       "or a FIFO (#656).", shown);
            errno = EINVAL;
            return -1;
        }
        if (replace && ftruncate(fd, 0) != 0) { int e = errno; close(fd); errno = e; return -1; }
        return fd;
    }
    if (errno != EEXIST) return fd;
    struct stat ls;
    if (!c->ext_log_open && fstatat(dirfd, name, &ls, AT_SYMLINK_NOFOLLOW) == 0
        && S_ISFIFO(ls.st_mode)) {
        /* The name can change after the check: open with no create and no
         * link, then require that the OPENED file is a FIFO. */
        int ff = openat(dirfd, name, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
        if (ff < 0 && errno == ENXIO) return ext_no_reader(c, shown, violation);
        if (ff >= 0 && ext_clear_nonblock(ff) < 0) return -1;
        struct stat fs;
        if (ff >= 0 && fstat(ff, &fs) == 0 && S_ISFIFO(fs.st_mode)) return ff;
        if (ff >= 0) close(ff);
    }
    ext_refuse_existing(c, shown, violation);
    errno = EEXIST;
    return -1;
}

int smartwire_set_unload_timestamp(smartwire_conn *c, int on)
{
    if (!c) return -1;
    c->unload_timestamp = on ? 1 : 0;
    return 0;
}

int smartwire_set_unload_overwrite(smartwire_conn *c, int on)
{
    if (!c) return -1;
    c->unload_overwrite = on ? 1 : 0;
    return 0;
}

/*
 * GH #51. ext_path_allowed() canonicalises the PARENT directory and then the
 * final component is opened by name, so a symlink there is followed, a hard
 * link to an outside file is opened, and a rename between the check and the
 * open swaps the target. When local_data_dir is set, this opens the final
 * component with O_NOFOLLOW (the open is the check), then validates the OPENED
 * descriptor with fstat(): a FIFO is allowed; a regular file must have link
 * count 1; anything else is refused.
 *
 * GH #98. The open walks down from a descriptor of the canonical root with
 * O_NOFOLLOW on every component (ext_open_beneath), so an intermediate
 * directory swapped for a symlink after the check is refused. Then, for a
 * write AND a load, the real path of the opened descriptor must lie inside the
 * root. Nothing is unlinked on a refusal: a name outside the root is not ours
 * to delete.
 *
 * Returns the stream. On NULL, *violation tells a policy refusal (c->err is
 * set; the caller takes its refusal path) from an ordinary open failure
 * (errno is kept for the caller's message). With local_data_dir unset this is
 * plain fopen(), unchanged.
 */
static FILE *ext_open_checked2(smartwire_conn *, const char *, int, int, int *);
static FILE *ext_open_checked(smartwire_conn *c, const char *path, int load, int *violation)
{
    return ext_open_checked2(c, path, load, c->unload_overwrite, violation);
}

/* (#656) replace = 1 lets a write replace an existing file (unload_overwrite). */
static FILE *ext_open_checked2_raw(smartwire_conn *c, const char *path, int load, int replace,
                                   int *violation);

/* (#862) Remember a file that an unload created by an exclusive create. */
static void ext_unl_forget(smartwire_conn *c)
{
    if (c->unl_name && c->unl_dirfd >= 0) close(c->unl_dirfd);
    free(c->unl_name);
    c->unl_name = NULL;
    c->unl_dirfd = -1;
}

static FILE *ext_open_checked2(smartwire_conn *c, const char *path, int load, int replace,
                               int *violation)
{
    FILE *f = ext_open_checked2_raw(c, path, load, replace, violation);
    if (f && !load && !replace && !c->ext_log_open) {
        struct stat st;
        char real[PATH_MAX * 2];
        if (fstat(fileno(f), &st) == 0 && S_ISREG(st.st_mode)) {
            /* The kernel path of the OPENED file: its parent directory is the
             * real one, so a swap of a path component later cannot redirect the
             * removal. Where the platform gives no such path, use the name. */
            if (ext_fd_path(fileno(f), real, sizeof real) != 0) {
                if (c->local_data_dir && path[0] != '/') {
                    char root[PATH_MAX];
                    if (!realpath(c->local_data_dir, root)) return f;
                    snprintf(real, sizeof real, "%s/%s", root, path);
                } else {
                    snprintf(real, sizeof real, "%s", path);
                }
            }
            char *slash = strrchr(real, '/');
            if (slash && slash[1]) {
                *slash = 0;
                int dfd = open(slash == real ? "/" : real, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
                if (dfd >= 0) {
                    ext_unl_forget(c);
                    c->unl_dirfd = dfd;
                    c->unl_name = strdup(slash + 1);
                    c->unl_dev = st.st_dev;
                    c->unl_ino = st.st_ino;
                }
            }
        }
    }
    return f;
}

/* (#862) The statement ended. When it failed, remove the file that it
 * created, so that the caller can run the same unload again: a partial file
 * must not stay behind as if it were a good result. The name is removed only
 * when it still points at the file that was created (device and inode by
 * lstat, no link followed): a file that someone put there since stays. The
 * original error stays the error; a failed removal is a WARNING and a note
 * at the end of the error text. */
static void ext_unl_finish(smartwire_conn *c, int failed)
{
    if (!c->unl_name || c->unl_dirfd < 0) return;
    if (failed) {
        /* Check and delete in the directory that holds the file (by its
         * descriptor, no link followed). Residual limit: between the check
         * and the unlink another process with write access to that directory
         * can swap the name; POSIX has no unlink by inode. */
        struct stat ls;
        char note[PATH_MAX + 160] = "";
        if (fstatat(c->unl_dirfd, c->unl_name, &ls, AT_SYMLINK_NOFOLLOW) != 0) {
            if (errno != ENOENT)
                snprintf(note, sizeof note, "the driver could not check the partial unload file \"%s\": %s",
                         c->unl_name, strerror(errno));
        } else if (ls.st_dev == c->unl_dev && ls.st_ino == c->unl_ino && S_ISREG(ls.st_mode)) {
            if (unlinkat(c->unl_dirfd, c->unl_name, 0) != 0 && errno != ENOENT)
                snprintf(note, sizeof note, "the driver could not remove the partial unload file \"%s\": %s",
                         c->unl_name, strerror(errno));
        }   /* else: the name points at another file now; keep it */
        if (note[0]) {
            fprintf(stderr, "smartwire: WARNING - %s\n", note);
            size_t n = strlen(c->err);
            snprintf(c->err + n, sizeof c->err - n, " (%s)", note);
        }
    }
    ext_unl_forget(c);
}

static FILE *ext_open_checked2_raw(smartwire_conn *c, const char *path, int load, int replace,
                                   int *violation)
{
    *violation = 0;
    /* (#656, owner decision) An unload creates a NEW file. Without
     * local_data_dir the server names the path, so a replace could destroy any
     * client file. O_EXCL makes the create and the existence check one atomic
     * step. Only replace = 1 (unload_overwrite) replaces a file (the #466
     * truncate). */
    if (!c->local_data_dir) {
        if (load) return fopen(path, "rb");
        int fd = ext_open_unload_target(c, AT_FDCWD, path, path, replace, 0, violation);
        if (fd < 0) return NULL;
        FILE *f = fdopen(fd, "wb");
        if (!f) { int e = errno; close(fd); errno = e; }
        return f;
    }
    char relbuf[PATH_MAX];
    path = ext_rel_to_root(c, path, relbuf, sizeof relbuf);

    char root[PATH_MAX];
    if (!realpath(c->local_data_dir, root)) {
        *violation = 1;
        nz_set_err(c, "external-table containment: local_data_dir \"%s\" cannot "
                   "be resolved: %s", c->local_data_dir, strerror(errno));
        return NULL;
    }
    int escape = 0;
    /* (#656) O_EXCL also refuses a symlink in the final component (EEXIST). */
    int wflags = O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (replace ? 0 : O_EXCL);
    int fd = ext_open_beneath(root, path,
                              load ? (O_RDONLY | O_NOFOLLOW | O_CLOEXEC) : wflags,
                              &escape);
    if (fd < 0 && !load && !escape && errno == EEXIST) {
        /* A FIFO holds no data to lose: keep the named-pipe unload working.
         * Re-open without O_CREAT; O_NOFOLLOW still refuses a symlink, and
         * the fstat() checks below run on the opened descriptor. */
        struct stat ls;
        if (!c->ext_log_open && lstat(path, &ls) == 0 && S_ISFIFO(ls.st_mode)) {
            fd = ext_open_beneath(root, path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, &escape);
            /* Check-then-open: the OPENED file must still be a FIFO, or an
             * existing regular file swapped in would take the rows. */
            struct stat fs;
            if (fd >= 0 && (fstat(fd, &fs) != 0 || !S_ISFIFO(fs.st_mode))) {
                close(fd);
                ext_refuse_existing(c, path, violation);
                return NULL;
            }
        } else {
            ext_refuse_existing(c, path, violation);
            return NULL;
        }
    }
    if (fd < 0 && !load && !escape && errno == ENXIO) {   /* #656: FIFO, no reader */
        ext_no_reader(c, path, violation);
        return NULL;
    }
    if (fd >= 0 && !load && ext_clear_nonblock(fd) < 0) return NULL;
    if (fd < 0) {
        if (escape) {
            *violation = 1;
            nz_set_err(c, "external-table path refused: the server asked for \"%s\", "
                       "and a directory on that path is a symbolic link or no longer "
                       "lies inside local_data_dir (GH #98).", path);
        } else if (errno == ELOOP || errno == EMLINK) {   /* final component is a symlink */
            *violation = 1;
            nz_set_err(c, "external-table path refused: the server asked for \"%s\", "
                       "whose final component is a symbolic link (GH #51). "
                       "local_data_dir does not allow links to be followed.", path);
        }
        return NULL;                               /* errno intact for the caller */
    }
    struct stat st;
    if (fstat(fd, &st) != 0) {
        int e = errno;
        close(fd);
        errno = e;
        return NULL;
    }
    const char *why = NULL;
    char real[PATH_MAX];
    if (S_ISFIFO(st.st_mode)) {
        /* allowed */
    } else if (!S_ISREG(st.st_mode)) {
        why = "is not a regular file or a FIFO";
    } else if (st.st_nlink != 1) {
        why = "is a regular file with more than one hard link";
    }
    if (!why && ext_fd_path(fd, real, sizeof real) == 0 && !ext_inside(root, real))
        why = "resolves outside the configured local_data_dir";   /* GH #98 */
    if (why) {
        *violation = 1;
        nz_set_err(c, "external-table path refused: the opened file \"%s\" %s "
                   "(GH #51/#98 containment check).", path, why);
        close(fd);
        return NULL;
    }
    /* (#466) Truncate only after every check: a refused file keeps its content. */
    if (!load && S_ISREG(st.st_mode) && ftruncate(fd, 0) != 0) {
        int e = errno; close(fd); errno = e;
        return NULL;
    }
    FILE *f = fdopen(fd, load ? "rb" : "wb");
    if (!f) { int e = errno; close(fd); errno = e; }
    return f;
}

/* (#656, owner decision) The unload name is taken and unload_timestamp is
 * on: write NAME.YYYYMMDD-HHMMSS (local time), then .2, .3, ... Each try is
 * exclusive and never follows a symlink (the same open as the first try).
 * A WARNING names the new file. Returns NULL with *violation set when no
 * name is free or another refusal happens. */
static FILE *ext_open_timestamped(smartwire_conn *c, const char *path, int *violation)
{
    char stamp[32], cand[PATH_MAX + 64];
    time_t now = time(NULL);
    struct tm lt;
    if (!localtime_r(&now, &lt) || strftime(stamp, sizeof stamp, "%Y%m%d-%H%M%S", &lt) == 0)
        return NULL;                         /* *violation stays set: refused */
    for (int n = 1; n <= 1000; n++) {
        int w = n == 1 ? snprintf(cand, sizeof cand, "%s.%s", path, stamp)
                       : snprintf(cand, sizeof cand, "%s.%s.%d", path, stamp, n);
        if (w >= (int)sizeof cand) return NULL;
        c->ext_exists = 0;
        FILE *f = ext_open_checked2(c, cand, 0, 0, violation);
        if (f) {
            char msg[sizeof cand + 200];
            snprintf(msg, sizeof msg, "unload file \"%s\" exists already; the driver wrote "
                     "the unload to \"%s\" (unload_timestamp, #656)", path, cand);
            notice_add(c, msg);
            fprintf(stderr, "smartwire: WARNING - %s\n", msg);
            return f;
        }
        if (!c->ext_exists) return NULL;     /* another refusal: keep it */
    }
    return NULL;
}

static FILE *ext_unload_init(smartwire_conn *c)
{
    unsigned char skip[26];
    if (read_n(c, skip, 26)) return NULL;               /* 10 preamble + 16 reserved */
    int32_t fn_len;
    if (read_i32(c, &fn_len)) return NULL;
    /* Wire-supplied length: a negative or absurd value would otherwise be
     * cast to size_t and drive an unbounded read_n() past a tiny malloc --
     * heap corruption on a hostile/corrupt server, which GH #5 treats as a
     * real scenario precisely because TLS verification defaults off. */
    if (fn_len < 0 || fn_len > 65536) { nz_set_err(c, "external table: bad path length %d", fn_len); return NULL; }
    char *path = malloc((size_t)fn_len + 1);
    if (!path || read_n(c, path, (size_t)fn_len)) { free(path); return NULL; }
    path[fn_len] = 0;                                   /* NUL may be counted in len */
    clean_path(path);
    FILE *f;
    if (c->guard_file) {
        /* (B2) A load never unloads: refuse, discard the bytes. */
        nz_set_err(c, "load guard: the server asked to write a data file during "
                      "a load; nothing was written");
        ext_refuse(c);
        f = fopen("/dev/null", "ab");
        if (!f) nz_set_err(c, "unload refused and /dev/null unavailable: %s", strerror(errno));
    } else if (ext_path_allowed(c, path) != 0) {      /* GH #5 */
        /* Refused. Keep speaking the protocol -- ack and stream as usual -- but
         * send the bytes to /dev/null so nothing lands outside the allowlist.
         * The statement fails at 'Z'. POSIX-only, like the rest of this file. */
        ext_refuse(c);
        f = fopen("/dev/null", "ab");
        if (!f) nz_set_err(c, "unload refused and /dev/null unavailable: %s", strerror(errno));
    } else {
        int violation;
        c->ext_exists = 0;
        f = ext_open_checked(c, path, 0, &violation);      /* GH #51 */
        if (!f && violation && c->ext_exists && c->unload_timestamp && !c->unload_overwrite)
            f = ext_open_timestamped(c, path, &violation);  /* #656 */
        if (violation) {
            ext_refuse(c);                     /* same path as a containment refusal */
            f = fopen("/dev/null", "ab");
            if (!f) nz_set_err(c, "unload refused and /dev/null unavailable: %s", strerror(errno));
        } else if (!f) nz_set_err(c, "unload: cannot open %s: %s", path, strerror(errno));
    }
    free(path);
    if (!f) return NULL;
    unsigned char ack[4] = {0,0,0,0};                   /* file open, start sending */
    if (raw_write(c, ack, 4)) { fclose(f); return NULL; }
    return f;
}

static int ext_unload_data(smartwire_conn *c, FILE *f)
{
    unsigned char pad[4];
    if (read_n(c, pad, 4)) { fclose(f); return -1; }    /* leading pad */
    for (;;) {
        int32_t status;
        if (read_i32(c, &status)) { fclose(f); return -1; }
        if (status == EXTAB_DATA) {
            int32_t n;
            if (read_i32(c, &n)) { fclose(f); return -1; }
            if (n < 0) { fclose(f); nz_set_err(c, "external table: bad block length %d", n); return -1; }
            unsigned char *blk = malloc((size_t)n);
            if (!blk || read_n(c, blk, (size_t)n)) { free(blk); fclose(f); return -1; }
            fwrite(blk, 1, (size_t)n, f);
            free(blk);
        } else if (status == EXTAB_DONE) {
            fclose(f);
            return 0;
        } else if (status == EXTAB_ERROR) {
            /* Read the full length even when it exceeds the buffers: the old
             * `if (n < sizeof emsg)` skipped the READ too, leaving the
             * payload on the socket -- and this connection is documented
             * reusable after errors, so the next statement then parsed the
             * leftover error text as frame bytes. Long messages are
             * truncated for display but always drained from the wire. */
            unsigned char l2[2]; char emsg[256] = "", eobj[256] = "";
            if (!read_n(c, l2, 2)) {
                uint16_t n = (uint16_t)((l2[0] << 8) | l2[1]);
                uint16_t keep = n < sizeof emsg ? n : (uint16_t)(sizeof emsg - 1);
                if (read_n(c, emsg, keep) == 0) {
                    emsg[keep] = 0;
                    for (uint16_t skip = keep; skip < n; skip++) read_byte(c);
                }
            }
            if (!read_n(c, l2, 2)) {
                uint16_t n = (uint16_t)((l2[0] << 8) | l2[1]);
                uint16_t keep = n < sizeof eobj ? n : (uint16_t)(sizeof eobj - 1);
                if (read_n(c, eobj, keep) == 0) {
                    eobj[keep] = 0;
                    for (uint16_t skip = keep; skip < n; skip++) read_byte(c);
                }
            }
            fclose(f);
            nz_set_err(c, "external table unload failed: %s (%s)", emsg, eobj);
            return -1;
        } else {
            fclose(f);          /* unknown status ends the stream */
            return 0;
        }
    }
}

/* (#29, #292) A load that cannot read its client file must answer the
 * server, or the statement waits for ever. The answer is the FIXED 12-byte
 * frame int32 ERROR, int16 2 "ER", int16 2 "OR" (live NPS 7.2 and 11.2, #292).
 * The server reads exactly 8 bytes after the status, whatever the lengths
 * say: a longer frame (message and file name) leaves its tail in the stream,
 * and the server reads that tail as a new command, answers "Socket command
 * type g unknown" and closes the session. So the frame carries no path and
 * no errno text (#51). The local reason stays in c->err. DONE would read as an
 * empty file.
 *
 * The server then answers 'x', 'e' (log files), 'E' and 'Z', and the session
 * stays open. This function does NOT read that answer: it records the failure
 * (ext_load_failed) and returns, so that the statement loop reads the answer
 * with its own framing and puts the local reason and the server text in one
 * error. It also starts the drain deadline of the statement: a server that
 * stays silent gets a cancel at half of it, and the connection is abandoned
 * (cancel first, then close: #264, #287) at the end of it.
 * Returns 0, or -1 when the frame could not be sent: the stream position is
 * unknown then, so the cancel goes out before the close (#287). */
static const unsigned char EXT_ERROR_FRAME[12] = {
    0, 0, 0, EXTAB_ERROR, 0, 2, 'E', 'R', 0, 2, 'O', 'R'
};
static void sw_abandon(smartwire_conn *c);
static void sw_note_server_error(smartwire_conn *c, const char *text);   /* (#817) */
static void sw_close_broken(smartwire_conn *c);

static int ext_load_error(smartwire_conn *c)
{
    char keep[512];
    snprintf(keep, sizeof keep, "%s", c->err);   /* a write error must not hide the file error */
    if (raw_write(c, EXT_ERROR_FRAME, sizeof EXT_ERROR_FRAME)) {
        snprintf(c->err, sizeof c->err, "%s", keep);
        sw_abandon(c);
        return -1;
    }
    snprintf(c->err, sizeof c->err, "%s", keep);
    snprintf(c->ext_load_local, sizeof c->ext_load_local, "%s", keep);
    c->ext_load_srv[0] = 0;
    c->ext_load_failed = 1;
    if (c->q && !c->q->drain_at) c->q->drain_at = sw_now_ms() + sw_drain_ms;
    return 0;
}

/* (#95) A NUL-terminated external-table name from the server. A hostile or
 * corrupt server could stream bytes with no NUL and grow the buffer without
 * limit, so the name is capped at EXT_MAX_NAME bytes. Past the cap the
 * connection is out of phase: it fails with a protocol error and is closed. */
#define EXT_MAX_NAME 65536

static int ext_read_cname(smartwire_conn *c, nz_buf *name, const char *what)
{
    for (;;) {
        int b = read_byte(c);
        if (b < 0) return -1;
        if (b == 0) return 0;
        if (name->len >= EXT_MAX_NAME) {
            /* (#264 review S2) No close here: the caller's fail path
             * sends the cancel first, then closes (sw_abandon). */
            nz_set_err(c, "protocol error: external-table %s name longer than %d "
                       "bytes (malformed message)", what, EXT_MAX_NAME);
            return -1;
        }
        if (buf_putc(name, (char)b)) { nz_set_err(c, "out of memory"); return -1; }
    }
}

/* (B2) The server asks for a file while the answer is being drained (after a
 * cancel or an error). Read the whole request and answer with the ERROR frame,
 * so the server ends the statement and the drain reads on to 'Z'. No file is
 * opened. Returns 0, or -1 on an I/O error. */
static int ext_late_file_request(smartwire_conn *c)
{
    unsigned char pad[4];
    if (read_n(c, pad, 4)) return -1;
    nz_buf name = {0};
    if (ext_read_cname(c, &name, "load file")) { free(name.p); return -1; }
    free(name.p);
    if (read_n(c, pad, 4)) return -1;                   /* host version */
    unsigned char one[4]; put_i32(one, 1);
    if (raw_write(c, one, 4)) return -1;
    if (read_n(c, pad, 4)) return -1;                   /* format */
    if (read_n(c, pad, 4)) return -1;                   /* block size */
    return raw_write(c, EXT_ERROR_FRAME, sizeof EXT_ERROR_FRAME);
}

/* (B2) Open the file that the server names while the load guard is set. The
 * name must lead to the guard file itself: it is opened with no symlink
 * follow and compared by device and inode. Any other file is refused with
 * a fixed text that holds no path. Returns the stream or NULL (c->err set). */
static FILE *ext_guard_open(smartwire_conn *c, const char *name)
{
    int fd = open(name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) ||
        st.st_dev != c->guard_dev || st.st_ino != c->guard_ino) {
        if (fd >= 0) close(fd);
        nz_set_err(c, "load guard: the server asked for a file that is not the "
                      "file of this load; nothing was served");
        return NULL;
    }
    FILE *f = fdopen(fd, "rb");
    if (!f) { close(fd); nz_set_err(c, "load guard: cannot read the load file"); }
    return f;
}

static int ext_load_file(smartwire_conn *c)
{
    unsigned char pad[4];
    if (read_n(c, pad, 4)) return -1;                   /* fixed pad */
    nz_buf name = {0};
    if (ext_read_cname(c, &name, "load file")) { free(name.p); return -1; }   /* (#95) */
    if (read_n(c, pad, 4)) { free(name.p); return -1; } /* host version */
    unsigned char one[4]; put_i32(one, 1);              /* client version = 1 */
    if (raw_write(c, one, 4)) { free(name.p); return -1; }
    if (read_n(c, pad, 4)) { free(name.p); return -1; } /* format (unused) */
    int32_t block;
    if (read_i32(c, &block)) { free(name.p); return -1; }
    if (c->guard_file) {
        /* (B2) A load with a guard: only the load's own file may go out. */
        FILE *gf = ext_guard_open(c, name.p ? name.p : "");
        free(name.p);
        if (!gf) return ext_load_error(c);
        /* The server must get the ERROR frame, or it waits for ever (#29). */
        if (block <= 0 || block > (1 << 24)) { fclose(gf); nz_set_err(c, "load: bad block size %d", block); return ext_load_error(c); }
        unsigned char *gb = malloc((size_t)block);
        if (!gb) { fclose(gf); nz_set_err(c, "out of memory"); return ext_load_error(c); }
        sw_set_ext_loading(c, 1);
        for (;;) {
            size_t got = fread(gb, 1, (size_t)block, gf);
            if (got > 0) {
                unsigned char hdr[8];
                put_i32(hdr, EXTAB_DATA); put_i32(hdr + 4, (uint32_t)got);
                if (raw_write(c, hdr, 8) || raw_write(c, gb, got)) {
                    sw_set_ext_loading(c, 0); free(gb); fclose(gf); return -1;
                }
            }
            if (got < (size_t)block) {
                if (ferror(gf)) {
                    nz_set_err(c, "load: read error on the load file");
                    sw_set_ext_loading(c, 0); free(gb); fclose(gf);
                    return ext_load_error(c);
                }
                break;
            }
        }
        free(gb); fclose(gf);
        unsigned char gdone[4]; put_i32(gdone, EXTAB_DONE);
        int grc = raw_write(c, gdone, 4);
        sw_set_ext_loading(c, 0);
        if (grc == 0) c->guard_served = 1;
        return grc;
    }
    if (ext_path_allowed(c, name.p ? name.p : "") != 0) {   /* GH #5 */
        /* Refused. Answer with the 12-byte EXTAB error frame, never DONE: DONE reads as
         * an empty file and an autocommit load would commit 0 rows. The frame
         * is fixed: no text, no name, never the resolved path or the root (a
         * probing oracle for a hostile server). The detailed reason stays in
         * c->err for the caller. */
        free(name.p);
        return ext_load_error(c);
    }
    int violation;
    FILE *f = ext_open_checked(c, name.p ? name.p : "", 1, &violation);   /* GH #51 */
    if (!f && violation) {
        /* Policy refusal: answer with the EXTAB error frame (never DONE, which
         * the server reads as an empty file), as for an unreadable file. */
        free(name.p);
        return ext_load_error(c);
    }
    if (!f) {
        nz_set_err(c, "load: cannot open %s: %s", name.p, strerror(errno));
        free(name.p);
        return ext_load_error(c);                      /* (#29, #292) */
    }
    char fname[1024];
    snprintf(fname, sizeof fname, "%s", name.p ? name.p : "");
    free(name.p);
    /* block size comes from the wire; a negative or absurd value would be
     * cast to size_t below (and the old code never checked the malloc). */
    if (block <= 0 || block > (1 << 24)) { fclose(f); nz_set_err(c, "load: bad block size %d", block); return -1; }
    unsigned char *buf = malloc((size_t)block);
    if (!buf) { fclose(f); nz_set_err(c, "out of memory"); return -1; }
    /* (#1065) While the file goes out, the server has no complete answer:
     * a cancel is sent at once, never held (session-settings 9.10.1). */
    sw_set_ext_loading(c, 1);
    for (;;) {
        size_t got = fread(buf, 1, (size_t)block, f);
        if (got > 0) {
            unsigned char hdr[8];
            put_i32(hdr, EXTAB_DATA); put_i32(hdr + 4, (uint32_t)got);
            if (raw_write(c, hdr, 8) || raw_write(c, buf, got)) {
                sw_set_ext_loading(c, 0);
                free(buf); fclose(f); return -1;
            }
        }
        if (got < (size_t)block) {                      /* short block = EOF or error */
            if (ferror(f)) {                            /* (#29) a read failed */
                nz_set_err(c, "load: read error on %s: %s", fname, strerror(errno));
                sw_set_ext_loading(c, 0);
                free(buf); fclose(f);
                return ext_load_error(c);
            }
            break;
        }
    }
    free(buf);
    fclose(f);
    unsigned char done[4]; put_i32(done, EXTAB_DONE);
    int drc = raw_write(c, done, 4);
    sw_set_ext_loading(c, 0);
    return drc;
}

/* (#656, owner decision) Open a server-named log file (.nzlog, .nzbad,
 * .nzstats). The open is exclusive and never follows a symlink. When the name
 * exists, the log goes to the first free name path.2, path.3, ...: never
 * append, never replace, never discard. used gets the name written. Returns
 * NULL when no name could be opened (*violation / errno as usual). */
static FILE *ext_open_log(smartwire_conn *c, const char *path, int *violation,
                          char *used, size_t usedlen)
{
    char cand[PATH_MAX + 64];
    for (int n = 1; n <= 1000; n++) {
        /* A name that does not fit is refused, never cut short: a cut name
         * is a path the user never named. */
        int w = n == 1 ? snprintf(cand, sizeof cand, "%s", path)
                       : snprintf(cand, sizeof cand, "%s.%d", path, n);
        if (w < 0 || w >= (int)sizeof cand) {
            *violation = 1;
            nz_set_err(c, "external-table write refused: the log file name \"%.200s...\" "
                       "is too long (#656)", path);
            errno = ENAMETOOLONG;
            return NULL;
        }
        c->ext_exists = 0;
        *violation = 0;
        FILE *f = NULL;
        /* (#656) A log never goes into an existing FIFO: a FIFO at the name
         * counts as taken, and the log goes to the next free name. */
        c->ext_log_open = 1;
        if (c->local_data_dir) {
            f = ext_open_checked2(c, cand, 0, 0, violation);
        } else {
            int fd = ext_open_unload_target(c, AT_FDCWD, cand, cand, 0, 1, violation);
            if (fd >= 0 && !(f = fdopen(fd, "wb"))) { int e = errno; close(fd); errno = e; }
        }
        c->ext_log_open = 0;
        if (f) { snprintf(used, usedlen, "%s", cand); return f; }
        if (!c->ext_exists) return NULL;            /* another failure: stop */
    }
    return NULL;
}

/* (#656) Tell the user that the log went to a new name. */
static void ext_log_renamed(smartwire_conn *c, const char *asked, const char *used)
{
    if (strcmp(asked, used) == 0) return;
    char msg[2 * (PATH_MAX + 64) + 160];
    snprintf(msg, sizeof msg, "load log file \"%s\" exists already; the driver wrote "
             "the log to \"%s\" (#656)", asked, used);
    notice_add(c, msg);
    fprintf(stderr, "smartwire: WARNING - %s\n", msg);
}

static int ext_receive_log(smartwire_conn *c)
{
    int32_t dl;
    if (read_i32(c, &dl)) return -1;
    if (dl < 0 || dl > 65536) { nz_set_err(c, "external table: bad log-dir length %d", dl); return -1; }
    char *dir = malloc((size_t)dl + 1);
    if (!dir || read_n(c, dir, (size_t)dl)) { free(dir); return -1; }
    dir[dl] = 0;
    clean_path(dir);                                    /* NUL counted in len */
    nz_buf name = {0};
    if (ext_read_cname(c, &name, "log file")) { free(dir); free(name.p); return -1; }   /* (#95) */
    int32_t type;
    if (read_i32(c, &type)) { free(dir); free(name.p); return -1; }
    const char *suffix = type == 1 ? ".nzlog" : type == 2 ? ".nzbad"
                       : type == 3 ? ".nzstats" : ".log";
    char path[PATH_MAX + 64];
    FILE *f = NULL;
    if (c->guard_file) {
        /* (B2) A load with a guard: the log goes into the load's own work
         * directory, with mode 0600, exclusive, no link followed. A log
         * that cannot be written is skipped with a warning; a log problem
         * never fails the load (#513, #516). */
        const char *base = name.p ? name.p : "";
        const char *sl = strrchr(base, '/');
        if (sl) base = sl + 1;
        char why[256] = "";
        for (int n = 1; n <= 100 && !f; n++) {
            int w = n == 1 ? snprintf(path, sizeof path, "%s/%s%s", c->guard_dir, base, suffix)
                           : snprintf(path, sizeof path, "%s/%s%s.%d", c->guard_dir, base, suffix, n);
            if (!*base || w < 0 || w >= (int)sizeof path) {
                snprintf(why, sizeof why, "the log file name is empty or too long");
                break;
            }
            int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
            if (fd < 0) {
                if (errno == EEXIST) continue;
                snprintf(why, sizeof why, "%s", strerror(errno));
                break;
            }
            if (!(f = fdopen(fd, "wb"))) { snprintf(why, sizeof why, "%s", strerror(errno)); close(fd); }
        }
        if (!f) {
            char msg[384];
            snprintf(msg, sizeof msg, "load log file skipped: %s", why[0] ? why : "too many log files");
            notice_add(c, msg);
            fprintf(stderr, "smartwire: WARNING - %s\n", msg);
        }
        free(dir); free(name.p);
    } else if (c->local_data_dir) {
        /* #516: the server names its own log directory (default /tmp), which
         * is never inside local_data_dir. Refusing it failed a load that the
         * server had already committed, and a caller that retried loaded the
         * rows twice. A log file is not data: write it under the same base
         * name inside local_data_dir, and when that is refused or fails, skip
         * it with a notice and a warning. The load result stays a success.
         * Same rule as Python #230 and Go #333. */
        const char *base = name.p ? name.p : "";
        const char *sl = strrchr(base, '/');
        if (sl) base = sl + 1;
        char root[PATH_MAX], why[512] = "";
        char keep[sizeof c->err];
        memcpy(keep, c->err, sizeof keep);
        path[0] = 0;
        if (!*base) snprintf(why, sizeof why, "the server sent no log file name");
        else if (!realpath(c->local_data_dir, root))
            snprintf(why, sizeof why, "local_data_dir \"%s\" cannot be resolved: %s",
                     c->local_data_dir, strerror(errno));
        else if (snprintf(path, sizeof path, "%s/%s%s", root, base, suffix) >= (int)sizeof path)
            snprintf(why, sizeof why, "the log file path is too long");
        else {
            int violation = 0;
            /* #656: a log file is server-named too: exclusive, no link,
             * a fresh name when it exists. */
            char used[PATH_MAX + 64];
            f = ext_open_log(c, path, &violation, used, sizeof used);
            if (f) ext_log_renamed(c, path, used);
            if (!f) snprintf(why, sizeof why, "%s",
                             violation ? c->err : strerror(errno));
        }
        memcpy(c->err, keep, sizeof keep);              /* a skipped log is not an error */
        if (!f) {
            char msg[768];
            snprintf(msg, sizeof msg, "load log file skipped: %s", why);
            notice_add(c, msg);
            fprintf(stderr, "smartwire: WARNING - %s\n", msg);
        }
        free(dir); free(name.p);
    } else {
        /* #656: a name that does not fit is skipped, never cut short. */
        int plen = snprintf(path, sizeof path, "%s/%s%s", dir, name.p ? name.p : "", suffix);
        free(dir); free(name.p);
        if (plen < 0 || plen >= (int)sizeof path) path[0] = 0;
        /* #656: the server names this path. Create the log file exclusively
         * and never follow a symlink, so a log cannot replace or redirect into
         * a client file. When the name exists, write to a fresh name. A log
         * that still cannot be written is skipped with a warning: the load
         * result stays a success (the #516 rule). */
        int violation = 0;
        char keep[sizeof c->err], used[PATH_MAX + 64];
        memcpy(keep, c->err, sizeof keep);
        if (path[0]) {
            f = ext_open_log(c, path, &violation, used, sizeof used);
            if (f) ext_log_renamed(c, path, used);
        } else {
            violation = 1;
            nz_set_err(c, "the log file path from the server is too long (#656)");
        }
        if (!f) {
            char msg[768];
            snprintf(msg, sizeof msg, "load log file skipped: %s",
                     violation ? c->err : strerror(errno));
            memcpy(c->err, keep, sizeof keep);          /* a skipped log is not an error */
            notice_add(c, msg);
            fprintf(stderr, "smartwire: WARNING - %s\n", msg);
        }
    }
    for (;;) {
        int32_t n;
        if (read_i32(c, &n)) { if (f) fclose(f); return -1; }
        if (n == 0) break;                              /* zero length = end */
        /* The block length is the server's word: cap it, and read through
         * one fixed buffer, never a malloc of that length. */
        if (n < 0 || n > (1 << 24)) {
            if (f) fclose(f);
            nz_set_err(c, "external table: bad log block length %d", n);
            return -1;
        }
        unsigned char blk[4096];
        for (int left = n; left > 0; ) {
            int take = left < (int)sizeof blk ? left : (int)sizeof blk;
            if (read_n(c, blk, (size_t)take)) { if (f) fclose(f); return -1; }
            if (f) fwrite(blk, 1, (size_t)take, f);
            left -= take;
        }
    }
    if (f) fclose(f);
    return 0;                  /* refusal reported at 'Z', not here */
}

/* (B2) Read one 'e' log message of the server and throw it away: nothing is
 * opened, nothing is written. The drain after a cancel or an error uses it,
 * because a log that the server names there (any directory) must never be
 * written. Same layout and caps as ext_receive_log. Returns 0, or -1. */
static int ext_skip_log(smartwire_conn *c)
{
    int32_t dl;
    if (read_i32(c, &dl)) return -1;
    if (dl < 0 || dl > 65536) { nz_set_err(c, "external table: bad log-dir length %d", dl); return -1; }
    unsigned char blk[4096];
    for (int left = dl; left > 0; ) {
        int take = left < (int)sizeof blk ? left : (int)sizeof blk;
        if (read_n(c, blk, (size_t)take)) return -1;
        left -= take;
    }
    nz_buf name = {0};
    if (ext_read_cname(c, &name, "log file")) { free(name.p); return -1; }
    free(name.p);
    int32_t type;
    if (read_i32(c, &type)) return -1;
    for (;;) {
        int32_t n;
        if (read_i32(c, &n)) return -1;
        if (n == 0) return 0;
        if (n < 0 || n > (1 << 24)) { nz_set_err(c, "external table: bad log block length %d", n); return -1; }
        for (int left = n; left > 0; ) {
            int take = left < (int)sizeof blk ? left : (int)sizeof blk;
            if (read_n(c, blk, (size_t)take)) return -1;
            left -= take;
        }
    }
}

/* ---- query channel ------------------------------------------------------------ */

/* (#153) After the SQL is sent, a failure before 'Z' (I/O, a frame that cannot
 * be decoded, an unknown message, an external-table abort) leaves the stream
 * at an unknown position. Every later call fails with "connection closed"
 * instead of reading an old answer. The server rolls back an open
 * transaction when the session ends, so the transaction flags are cleared. */
static void sw_close_broken(smartwire_conn *c)
{
    c->closed = 1;
    c->in_tx = 0;
    c->tx_failed = 0;
    /* Do not say it twice: a path that closed already (the failed write of
     * the load ERROR frame) goes on to the statement's fail label. */
    if (strstr(c->err, "; connection closed")) return;
    size_t n = strlen(c->err);
    if (n + 1 < sizeof c->err)
        snprintf(c->err + n, sizeof c->err - n, "; connection closed");
}

/* Append text to c->err, cut at the buffer end. */
static void sw_err_append(smartwire_conn *c, const char *fmt, const char *arg)
{
    size_t n = strlen(c->err);
    if (n + 1 < sizeof c->err) snprintf(c->err + n, sizeof c->err - n, fmt, arg);
}

/* (#264) The stream position is lost (inside a message, a write that may be
 * half sent, a failed drain) while the server may still run the statement.
 * NPS 7.2 restarts the whole system when a client closes its socket under a
 * running query (#188). So send the CancelRequest first and wait until the
 * server closes the cancel socket; only then close our socket. Before, the
 * socket stayed open, and the caller's smartwire_close() closed it later
 * with no cancel at all. */
static void sw_abandon(smartwire_conn *c)
{
    if (c->fd >= 0) {
        /* (#816, owner decision) The drain of an early stream end sends no
         * cancel, also when its drain timeout passes. */
        /* (#1065) But a cancel that the caller asked for and that is still
         * held goes out before the socket closes: a held cancel is never
         * dropped (session-settings 9.10.1, last rule). */
        pthread_mutex_lock(&c->cancel_mu);
        int was_held = c->held;
        c->held = 0;
        atomic_store(&c->held_flag, 0);
        pthread_mutex_unlock(&c->cancel_mu);
        if (c->have_key && (was_held || !(c->q && c->q->idle_expired))) {
            char why[256];
            if (sw_cancel_request(c, why, sizeof why))
                sw_err_append(c, " (the cancel before the close failed: %s)", why);
        }
        /* An SSL object stays until smartwire_close() frees it; nothing
         * reads through it once the connection is marked closed. */
        close(c->fd);
        c->fd = -1;
    }
    sw_close_broken(c);
}

/* (#264) One message type byte and its marker are read, and the frame
 * is a length-framed one: read and discard its body. */
static int sw_is_framed_type(int r)
{
    return r > 0 && strchr("ZCTDXYNPLEIK", r) != NULL;
}

/* (#264) The failure came at a message boundary (an 'x' parser abort read
 * whole, a whole frame of a type that has no place in an answer). The server
 * may still run the statement, but the stream is in step. So: send the
 * cancel, read and discard the answer to 'Z' within the drain deadline
 * (the cancel goes out once more at half of it, as in #188), and keep the
 * connection. This is the rule of Python _recover_stream, Elixir #240 and
 * Julia #260. Returns 0 when 'Z' came; else -1 with c->err kept, and the
 * caller abandons the connection. */
/* (#1065) Read one byte when one comes within wait_ms. Returns the byte, -2
 * when none came, or -1 with c->err set. It works on a blocking and on a
 * non-blocking socket: poll() waits, and a read runs only when data is
 * there. No byte is lost: a TLS record that is not complete stays in the
 * TLS buffer. */
static int sw_try_byte(smartwire_conn *c, int wait_ms)
{
    if (c->fd < 0) { nz_set_err(c, "connection closed"); return -1; }
    long long until = sw_now_ms() + wait_ms;
    for (;;) {
        short ev = POLLIN;
        int ready = 0;
#ifndef SMARTWIRE_NO_TLS
        if (c->ssl && SSL_has_pending(c->ssl)) ready = 1;
#endif
        if (!ready) {
            long long left = until - sw_now_ms();
            struct pollfd p = { c->fd, ev, 0 };
            int pr = poll(&p, 1, left > 0 ? (int)left : 0);
            if (pr < 0 && errno == EINTR) continue;
            if (pr < 0) { nz_set_err(c, "poll: %s", strerror(errno)); return -1; }
            if (pr == 0) return -2;
        }
        unsigned char b;
#ifndef SMARTWIRE_NO_TLS
        if (c->ssl) {
            int r = SSL_read(c->ssl, &b, 1);
            if (r == 1) return b;
            int e = SSL_get_error(c->ssl, r);
            if (e == SSL_ERROR_WANT_READ || e == SSL_ERROR_WANT_WRITE) {
                if (sw_now_ms() >= until) return -2;
                continue;
            }
            nz_set_err(c, "SSL_read failed");
            return -1;
        }
#endif
        ssize_t r = read(c->fd, &b, 1);
        if (r == 1) return b;
        if (r < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (sw_now_ms() >= until) return -2;
            continue;
        }
        nz_set_err(c, "connection closed mid-message");
        return -1;
    }
}

static void notice_add(smartwire_conn *c, const char *text);
static unsigned char *read_body(smartwire_conn *c, int32_t *len_out);

/* (#1065) Between two statements, in a transaction, after a cancel that can
 * have crossed the end of an answer: read the late 'E' and its 'Z' when
 * they come within wait_ms. Returns 1 (read: the server aborted the
 * transaction; srv holds its text), 0 (nothing came), or -1 (the read
 * failed; the connection is closed). The session is idle on the server, so
 * a failure closes with NO cancel: one more cancel would be late again. */
static int sw_late_take(smartwire_conn *c, int wait_ms, char *srv, size_t srvlen)
{
    if (srvlen) srv[0] = 0;
    int r = sw_try_byte(c, wait_ms);
    if (r == -2) return 0;
    sw_qstate tq, *outer = c->q;
    memset(&tq, 0, sizeof tq);
    tq.start_epoch = atomic_load(&c->cancel_epoch);
    tq.idle_ms = sw_drain_ms;                   /* a silent server cannot block */
    c->q = &tq;
    int got_e = 0, at_z = 0;
    while (r >= 0) {
        unsigned char marker[4];
        if (read_n(c, marker, 4)) break;
        if (r != 'E' && r != 'N' && r != 'Z') {
            nz_set_err(c, "protocol error: message type 0x%02x between two statements", r);
            break;
        }
        int32_t len;
        unsigned char *body = read_body(c, &len);
        if (!body) break;
        if (r == 'E' && !got_e) {
            got_e = 1;
            body[strcspn((char *)body, "\r\n")] = 0;
            snprintf(srv, srvlen, "%s", (char *)body);
            sw_note_server_error(c, (char *)body);
        } else if (r == 'N') {
            notice_add(c, (const char *)body);
        }
        free(body);
        if (r == 'Z') { at_z = 1; break; }
        /* After the 'E' its 'Z' must come. After a notice alone, nothing
         * more may come. */
        r = got_e ? read_byte(c) : sw_try_byte(c, 0);
        if (r == -2) { c->q = outer; return 0; }
    }
    if (at_z && got_e) { c->q = outer; return 1; }
    if (at_z) nz_set_err(c, "protocol error: ReadyForQuery between two statements");
    tq.idle_expired = 1;                        /* sw_abandon(): no cancel */
    sw_abandon(c);
    c->q = outer;
    return -1;
}

static int sw_contains_ci(const char *hay, const char *needle);
/* (#1065) The two texts that NPS sends for a cancelled statement
 * (session-settings 9.10). */
static int sw_is_cancel_text(const char *t)
{
    return sw_contains_ci(t, "Query was cancelled") ||
           sw_contains_ci(t, "transaction block is aborted");
}

static int sw_recover(smartwire_conn *c)
{
    sw_qstate *q = c->q;
    if (!q) return -1;
    char keep[512], cwhy[256] = "", srv[256] = "";
    snprintf(keep, sizeof keep, "%s", c->err);
    /* No cancel key or a failed send: drain anyway; the statement may end
     * by itself within the deadline. */
    int crc = sw_cancel_request(c, cwhy, sizeof cwhy);
    /* (#1065) This cancel can reach the server after the 'Z': the end of
     * the statement then looks for the late 'E'. */
    if (crc == 0) q->cancel_sent = 1;
    if (!q->drain_at) q->drain_at = sw_now_ms() + sw_drain_ms;
    int at_z = 0;
    for (;;) {
        int r = read_byte(c);
        if (r < 0) break;
        unsigned char marker[4];
        if (read_n(c, marker, 4)) break;
        /* (B2) The frames of a load that the server may still send: 'x' parser
         * abort, 'e' log file (read and thrown away, never written), 'l' a late
         * file request (answered with the ERROR frame). Read each to its
         * end: a close in the middle of an answer restarts NPS 7.2 (#188). */
        if (r == 'x') {
            unsigned char sk[4];
            if (read_n(c, sk, 4)) break;
            continue;
        }
        if (r == 'e') {
            if (ext_skip_log(c)) break;
            continue;
        }
        if (r == 'l') {
            if (ext_late_file_request(c)) break;
            continue;
        }
        if (!sw_is_framed_type(r)) {
            nz_set_err(c, "unexpected message type 0x%02x while draining", r);
            break;
        }
        int32_t len;
        unsigned char *body = read_body(c, &len);
        if (!body) break;
        if (r == 'C') {
            if (strcmp((char *)body, "BEGIN") == 0) { c->in_tx = 1; c->tx_failed = 0; }
            else if (strcmp((char *)body, "COMMIT") == 0 || strcmp((char *)body, "ROLLBACK") == 0)
                c->in_tx = c->tx_failed = 0;
        } else if (r == 'E' && !*srv) {
            body[strcspn((char *)body, "\r\n")] = 0;
            snprintf(srv, sizeof srv, "%s", (char *)body);
            sw_note_server_error(c, srv);                        /* (#817) */
            if (sw_is_cancel_text(srv)) q->saw_cancel_err = 1;   /* (#1065) */
        }
        free(body);
        if (r == 'Z') { sw_mark_answered(c); at_z = 1; break; }
    }
    char derr[512];
    snprintf(derr, sizeof derr, "%s", c->err);
    snprintf(c->err, sizeof c->err, "%s", keep);
    if (!at_z) {
        sw_err_append(c, " (the drain to ReadyForQuery failed: %.300s)", derr);
        return -1;
    }
    /* The statement failed: an open transaction is failed too. */
    if (c->in_tx) c->tx_failed = 1;
    if (*srv) sw_err_append(c, "; server: %s", srv);
    /* (#264 review S1) A refusal recorded in this statement is part of its
     * failure. Report it here and clear it: the connection stays open, and
     * a refusal left set would fail the NEXT healthy call. */
    if (c->ext_refused) {
        char ref[256];
        snprintf(ref, sizeof ref, "%.250s", c->ext_refused_err);
        sw_err_append(c, "; also: %s", ref);
        c->ext_refused = 0;
        c->ext_refused_err[0] = 0;
    }
    if (crc) sw_err_append(c, " (no cancel was sent: %s)", cwhy);
    sw_err_append(c, "%s", "; the rest of the answer was read to its end, and the "
                           "connection stays open");
    return 0;
}

/* (#153) Free the results of the previous call that the caller did not take. */
static void results_clear(smartwire_conn *c)
{
    for (int i = c->result_pos; i < c->nresults; i++) smartwire_result_free(c->results[i]);
    free(c->results);
    c->results = NULL;
    c->nresults = c->result_pos = 0;
    c->has_deferred_err = 0;
    c->deferred_err[0] = 0;
}

static int results_push(smartwire_conn *c, smartwire_result *r)
{
    smartwire_result **nr = realloc(c->results, sizeof *nr * (size_t)(c->nresults + 1));
    if (!nr) return -1;
    c->results = nr;
    c->results[c->nresults++] = r;
    return 0;
}

/* NPS block comments NEST (proven live 2026-12-13 on 7.2 and 11.2): the first
 * comment end does not close a comment that holds another comment. A scanner that stops at the first
 * end reads the rest of the comment as SQL, and a bound value or a keyword
 * check then differs from what the server runs. s points at the opening
 * slash-star. Returns the pointer after the matching end, or NULL when the
 * comment has no end. */
static const char *sw_block_comment_end(const char *s)
{
    int depth = 0;
    do {
        if (!*s) return NULL;
        if (s[0] == '/' && s[1] == '*') { s += 2; depth++; }
        else if (s[0] == '*' && s[1] == '/') { s += 2; depth--; }
        else s++;
    } while (depth > 0);
    return s;
}

/* (#153) The first keyword of the SQL text, after blanks, ';', -- comments and
 * slash-star comments, matched without regard to case. Used only to let
 * ROLLBACK through, and to turn COMMIT into ROLLBACK, in a failed
 * transaction: the server decides everything else. */
static int sw_first_keyword_is(const char *s, const char *kw)
{
    for (;;) {
        /* ';' too: "; ROLLBACK" is an empty statement and then ROLLBACK. */
        while (*s == ' ' || *s == '\t' || *s == '\n' || *s == '\r' || *s == '\f' || *s == '\v' ||
               *s == ';') s++;
        /* NPS ends a "--" comment at the first CR or LF (proven live on 7.2
         * and 11.2: "SELECT 1 AS a --x<CR>, 2 AS b" gives two columns). A
         * scanner that waits for LF only reads text as a comment that the
         * server reads as SQL. */
        if (s[0] == '-' && s[1] == '-') { while (*s && *s != '\n' && *s != '\r') s++; continue; }
        if (s[0] == '/' && s[1] == '*') {
            const char *e = sw_block_comment_end(s);
            if (!e) return 0;
            s = e;
            continue;
        }
        break;
    }
    size_t n = strlen(kw);
    if (strncasecmp(s, kw, n) != 0) return 0;
    char nx = s[n];
    return !(nx == '_' || (nx >= '0' && nx <= '9') ||
             (nx >= 'a' && nx <= 'z') || (nx >= 'A' && nx <= 'Z'));
}

static int sw_blank(const char *s)
{
    for (; *s; s++)
        if (!(*s == ' ' || *s == '\t' || *s == '\n' || *s == '\r' || *s == '\f' || *s == '\v'))
            return 0;
    return 1;
}

/* (#251) A COMMIT sent as SQL text: COMMIT, COMMIT WORK, END. */
static int sw_is_commit(const char *sql)
{
    return sw_first_keyword_is(sql, "COMMIT") || sw_first_keyword_is(sql, "END");
}
/* (#282) needle in hay, ASCII case-insensitive (no strcasestr on every
 * platform this library builds on). */
static int sw_contains_ci(const char *hay, const char *needle)
{
    size_t n = strlen(needle);
    for (; *hay; hay++)
        if (strncasecmp(hay, needle, n) == 0) return 1;
    return 0;
}
#define SW_COMMIT_IGNORED "the transaction was rolled back, not committed: the " \
                          "server ignored COMMIT (SQLSTATE 40000): %s"

#define SW_COMMIT_UNKNOWN "commit outcome unknown: the answer to COMMIT broke off " \
                          "(SQLSTATE 08007)"
#define SW_COMMIT_ROLLED_BACK "the transaction was rolled back, not committed: the " \
                              "server answered COMMIT with ROLLBACK (SQLSTATE 40000)"

#define SW_ABORTED_MSG "the transaction is aborted because an earlier statement " \
                       "failed; roll back (SQLSTATE 25P02)"
/* (#1065) The texts after a late cancel aborted the transaction. */
#define SW_LATE_ABORTED "the transaction is aborted: a cancel reached the server after " \
                        "the answer of the statement before; roll back (SQLSTATE 25P02)"
#define SW_LATE_COMMIT "the transaction was rolled back, not committed: a cancel reached " \
                       "the server after the answer of the statement before and aborted " \
                       "the transaction (SQLSTATE 40000)"

/* (#817) NPS sends no SQLSTATE in its error frame (live, 7.2 and 11.2): the
 * frame holds only the text. These rows map the text to a SQLSTATE. They are
 * a copy of the active rows of the sync Python driver's error-rules.json, in
 * rule_order; `make check` fails when the copy is stale. First match wins (a
 * case-insensitive substring). No match gives no code: never a guess. */
/* BEGIN GENERATED sqlstate rules (tools/gen_sqlstate_rules.py) */
static const struct { int rule_order; const char *match; const char *sqlstate; }
sw_sqlstate_rules[] = {
    { 10, "field cannot contain null values", "23502" },
    { 20, "cannot insert a duplicate key", "23505" },
    { 30, "divide by 0", "22012" },
    { 40, "too large for column", "22001" },
    { 50, "out of range", "22003" },
    { 55, "numeric overflow", "22003" },
    { 56, "bit arithmetic", "22003" },
    { 57, "precision range error", "22003" },
    { 60, "pg_atoi: error in", "22P02" },
    { 65, "input format", "22P02" },
    { 70, "external representation", "22007" },
    { 75, "invalid date.", "22007" },
    { 76, "can't take sqrt of a negative number", "2201F" },
    { 77, "can't take log of zero", "2201E" },
    { 78, "can't take log of a negative number", "2201E" },
    { 79, "result is a nan", "22000" },
    { 80, "password authentication failed", "28P01" },
    { 90, "relation does not exist", "42P01" },
    { 100, "already exists", "42P07" },
    { 110, "expecting a keyword", "42601" },
    { 120, "query was cancelled", "57014" },
};
/* END GENERATED sqlstate rules */

/* (#817) Remember a server error text and its SQLSTATE. */
static void sw_note_server_error(smartwire_conn *c, const char *text)
{
    free(c->srv_err);
    c->srv_err = strdup(text);          /* NULL on no memory: then no code */
    c->srv_state[0] = 0;
    for (size_t i = 0; i < sizeof sw_sqlstate_rules / sizeof sw_sqlstate_rules[0]; i++)
        if (sw_contains_ci(text, sw_sqlstate_rules[i].match)) {
            snprintf(c->srv_state, sizeof c->srv_state, "%s", sw_sqlstate_rules[i].sqlstate);
            break;
        }
}

/* (#817) Where c->err holds the last server text, or NULL. c->err has a
 * fixed size, so a long text (with a prefix of the library) can be cut at
 * its end: then the cut part must equal the start of the full server text,
 * and at least 16 bytes of it must be there. */
static const char *sw_find_server_text(const smartwire_conn *c)
{
    if (!c->srv_err || !c->srv_err[0]) return NULL;
    size_t m = strlen(c->srv_err);
    size_t elen = strlen(c->err);
    int cut = elen + 1 >= sizeof c->err;
    for (const char *p = strchr(c->err, c->srv_err[0]); p; p = strchr(p + 1, c->srv_err[0])) {
        size_t n = strlen(p);
        if (n >= m) {
            if (strncmp(p, c->srv_err, m) == 0) return p;
        } else if (cut && n >= 16 && strncmp(p, c->srv_err, n) == 0) {
            return p;
        }
    }
    return NULL;
}

const char *smartwire_sqlstate(const smartwire_conn *c)
{
    if (!c || !c->err[0]) return "";
    smartwire_conn *m = (smartwire_conn *)c;     /* state_out is a cache */
    /* A code the library made itself is in its text: "(SQLSTATE 25P02)".
     * A server text can hold user data (a value in the error), so a code
     * INSIDE the server text never counts: the library writes its own code
     * before the server text that it quotes. */
    const char *srv = sw_find_server_text(c);
    const char *p = strstr(c->err, "(SQLSTATE ");
    if (p && (!srv || p < srv) && strlen(p) >= 16 && p[15] == ')') {
        memcpy(m->state_out, p + 10, 5);
        m->state_out[5] = 0;
        return m->state_out;
    }
    /* A server error: only while the error still holds the server text, so
     * a later client error never gets the code of an old server error. */
    if (c->srv_state[0] && srv) return c->srv_state;
    return "";
}

/* Record the FIRST statement error of a call; later ones are consequences. */
static void sw_stmt_error(smartwire_conn *c, int *have_err, const char *fmt, const char *arg)
{
    if (*have_err) return;
    *have_err = 1;
    nz_set_err(c, fmt, arg);
}

/*
 * (#153) Run one SQL string and collect one result per statement into
 * c->results, in order. Returns 0, or -1 with c->err set. On a server error in
 * statement k the results of statements 1..k-1 stay in c->results, and the
 * stream is read to ReadyForQuery, so the connection stays in step.
 */
static int sw_run_ex(smartwire_conn *c, const char *sql, int internal);
static int sw_run_core(smartwire_conn *c, const char *sql, int internal);
static int sw_read_answer(smartwire_conn *c, sw_rd *rd);

static int sw_run(smartwire_conn *c, const char *sql) { return sw_run_ex(c, sql, 0); }

/* (#188) Prefix c->err with what the cancel did. */
static void sw_err_prefix(smartwire_conn *c, const char *pre)
{
    char was[512];
    snprintf(was, sizeof was, "%s", c->err);
    nz_set_err(c, "%s: %s", pre, was);
}

/* (#188) Run one statement under its timeout and cancel deadlines. The core
 * reads the answer as always; sw_wait_readable() sends the cancel when the
 * timeout passes and ends the drain at its deadline. Afterwards:
 * - a cancelled statement reports why it failed;
 * - a statement that ended before the cancel took effect keeps its result;
 * - a transaction that THIS call opened (a cancel that hit "BEGIN; ...")
 *   is rolled back with a deadline, so no half-done transaction is left.
 *   A transaction the caller opened earlier stays FAILED: the caller ends it
 *   (#153 rules), so later statements never run outside it by surprise. */
/* (#816) The start and the end of one statement, shared by sw_run_ex() and
 * the stream calls. sw_stmt_begin() marks the statement as running (from now
 * on smartwire_cancel() sends a CancelRequest) and starts its timeout. */
static int sw_late_take(smartwire_conn *c, int wait_ms, char *srv, size_t srvlen);

static void sw_stmt_begin(smartwire_conn *c, sw_qstate *q, int internal)
{
    memset(q, 0, sizeof *q);
    /* A ROLLBACK the library sends itself always has a deadline. */
    q->timeout_ms = internal ? sw_drain_ms : c->query_timeout_ms;
    /* (addendum 4) Read the start epoch under the cancel lock, BEFORE the
     * statement is marked as running: a cancel sent after that point bumps
     * the epoch later and is seen; none can fall between the two. */
    pthread_mutex_lock(&c->cancel_mu);
    q->start_epoch = atomic_load(&c->cancel_epoch);
    if (!c->q) {
        c->stmt_no = ++c->stmt_seq;            /* smartwire_cancel() may send now */
        /* A smartwire_cancel_signal() from before this statement had
         * nothing to cancel. */
        atomic_store(&c->cancel_req, 0);
    }
    /* (#1065) The state of the held cancel belongs to one statement. */
    c->stmt_answered = 0;
    c->sent_count = 0;
    c->held = 0;
    c->sock_waiting = c->ext_loading = 0;
    atomic_store(&c->held_flag, 0);
    atomic_store(&c->sent_timeout, 0);
    pthread_mutex_unlock(&c->cancel_mu);
    if (q->timeout_ms > 0) q->timeout_at = sw_now_ms() + q->timeout_ms;
}

/* top = the statement is not nested in another one (c->q is back to NULL). */
static int sw_stmt_end(smartwire_conn *c, sw_qstate *q, int top, int in_tx_before, int rc)
{
    if (top) {
        /* (F2 addendum 3) The statement is over: no new cancel is sent for
         * it, and every cancel already on its way finishes its EOF read
         * (the server has then applied it) before the next statement can
         * go out. At most the cancel deadline. */
        pthread_mutex_lock(&c->cancel_mu);
        c->stmt_no = 0;
        c->held = 0;                            /* (#1065) a held cancel is void */
        atomic_store(&c->held_flag, 0);
        pthread_cond_broadcast(&c->cancel_cv);  /* a waiting smartwire_close() */
        sw_wait_inflight(c, sw_cancel_io_ms + 1000);
        pthread_mutex_unlock(&c->cancel_mu);
        /* (#1065) A cancel that went out after the last read of the
         * statement (the watcher, smartwire_cancel()). */
        if (!q->cancel_sent && atomic_load(&c->cancel_epoch) != q->start_epoch) {
            q->cancel_sent = 1;
            if (q->tmo_fired && atomic_load(&c->sent_timeout)) q->timed_out = 1;
            else q->user_cancelled = 1;
        }
        /* (#1065, session-settings 9.10.1) A cancel went out, and the answer
         * held no cancel error: the cancel can have reached the server
         * after the 'Z'. In a transaction the server then aborts it and
         * sends a late 'E' and 'Z'. Wait a short time for them and read
         * them, so the next statement never reads them as its answer. The
         * transaction is failed, and this call fails as a cancelled call.
         * When nothing comes, the next statement looks again. */
        if (q->cancel_sent && !q->saw_cancel_err && c->in_tx && !c->closed && c->fd >= 0) {
            char keep[512], srv[256] = "";
            snprintf(keep, sizeof keep, "%s", c->err);
            int lr = sw_late_take(c, sw_late_wait_ms, srv, sizeof srv);
            if (lr == 1) {
                c->tx_failed = 1;
                if (rc == 0) {
                    nz_set_err(c, "the cancel reached the server after the complete answer and "
                                  "aborted the open transaction; roll back: %s", srv);
                    rc = -1;
                } else {
                    snprintf(c->err, sizeof c->err, "%s", keep);
                }
            } else if (lr == 0) {
                snprintf(c->err, sizeof c->err, "%s", keep);
                c->late_possible = 1;
            } else {
                rc = -1;                        /* the connection is closed */
            }
        }
    }
    if (!(q->timed_out || q->user_cancelled) || rc == 0 || c->closed) return rc;

    char pre[128];
    if (q->timed_out)
        snprintf(pre, sizeof pre, "query timed out after %d ms and was cancelled", q->timeout_ms);
    else
        snprintf(pre, sizeof pre, "statement cancelled by smartwire_cancel()");
    sw_err_prefix(c, pre);
    if (c->in_tx && !in_tx_before) {
        char why[512];
        snprintf(why, sizeof why, "%s", c->err);
        int rbrc = sw_run_ex(c, "ROLLBACK", 1);
        results_clear(c);
        nz_set_err(c, "%s; the transaction this call opened is %s", why,
                   rbrc ? "NOT rolled back (the ROLLBACK failed)" : "rolled back");
        if (!rbrc) { c->in_tx = 0; c->tx_failed = 0; }
    }
    return rc;
}

static int sw_run_ex(smartwire_conn *c, const char *sql, int internal)
{
    sw_qstate q;
    sw_qstate *outer = c->q;
    int in_tx_before = c->in_tx;
    sw_stmt_begin(c, &q, internal);
    c->q = &q;
    int rc = sw_run_core(c, sql, internal);
    c->q = outer;
    return sw_stmt_end(c, &q, !outer, in_tx_before, rc);
}

/* internal = 1: a ROLLBACK the library sends for the caller's COMMIT. Its
 * notices are ADDED to those of the caller's call, not put in their place
 * (#153 review: a failed COMMIT lost its own notices). */
/* (#816) Check and send one SQL text; the answer is not read yet. Returns
 * 0 when the text went out, or -1 with c->err set (refused, or the write
 * failed and the connection was abandoned). */
static int sw_send_query(smartwire_conn *c, const char *sql, int internal)
{
    c->err[0] = 0;
    /* (#264 review S1) A refusal belongs to the statement that recorded it.
     * Since #264 a connection can outlive a statement that never reached
     * its own 'Z' check, so never let a refusal carry over to this one. */
    c->ext_load_failed = 0;               /* (#292) likewise */
    ext_unl_forget(c);                    /* (#862) a new call: no file of an older call */
    c->ext_refused = 0;
    c->ext_refused_err[0] = 0;
    c->update_count = -1;
    results_clear(c);
    if (!internal) notices_clear(c);
    if (c->closed) { nz_set_err(c, "connection closed"); return -1; }   /* (#29) */

    /* (#1065) A cancel of the statement before can have reached the server
     * after its 'Z'. A late 'E' that is here already is read FIRST: the
     * transaction is then failed, so the rules below refuse this statement
     * (25P02) and turn COMMIT into ROLLBACK (40000). */
    int late_aborted = 0;
    if (c->late_possible && !c->in_tx) c->late_possible = 0;
    if (c->late_possible) {
        char srv[256];
        int lr = sw_late_take(c, 0, srv, sizeof srv);
        if (lr < 0) return -1;
        if (lr == 1) { c->tx_failed = 1; c->late_possible = 0; late_aborted = 1; c->err[0] = 0; }
    }

    /* (#153) NPS answers an empty or blank string with EmptyQueryResponse.
     * That is never what the caller meant (an empty variable, a bad split),
     * so refuse it here and send nothing. */
    if (sw_blank(sql)) {
        nz_set_err(c, "empty SQL statement: nothing was sent to the server");
        return -1;
    }

    /* (#153) In a failed transaction the server ignores every statement and
     * still answers with a tag, and it answers COMMIT with "COMMIT" while it
     * rolls back. So refuse the statement here, and make COMMIT a ROLLBACK
     * that reports a failure: nothing may read as committed. */
    if (c->tx_failed && !sw_first_keyword_is(sql, "ROLLBACK")) {
        if (sw_first_keyword_is(sql, "COMMIT")) {
            int rc = sw_run_ex(c, "ROLLBACK", 1);
            results_clear(c);
            if (rc) {
                char why[512];
                snprintf(why, sizeof why, "%s", c->err);
                nz_set_err(c, "COMMIT refused: the transaction failed, and the "
                              "ROLLBACK sent in its place failed too: %s", why);
            } else if (late_aborted) {
                nz_set_err(c, "%s", SW_LATE_COMMIT);
            } else {
                nz_set_err(c, "the transaction was rolled back, not committed: "
                              "a statement in it failed (SQLSTATE 40000)");
            }
            return -1;
        }
        nz_set_err(c, "%s", late_aborted ? SW_LATE_ABORTED : SW_ABORTED_MSG);
        return -1;
    }
    dbos_free(&c->dbos);                                /* per-statement */

    /* ['P'][0xFFFFFFFF marker][sql][NUL] — the simple-query message */
    size_t slen = strlen(sql);
    unsigned char *msg = malloc(slen + 6);
    if (!msg) { nz_set_err(c, "out of memory"); return -1; }
    msg[0] = 'P'; memset(msg + 1, 0xFF, 4);
    memcpy(msg + 5, sql, slen);
    msg[slen + 5] = 0;
    int werr = raw_write(c, msg, slen + 6);
    free(msg);
    /* Part of the message may be sent: the server may run it (#264). */
    if (werr) {
        /* (#251) The server may have received the COMMIT and committed. */
        if (sw_is_commit(sql)) sw_err_prefix(c, SW_COMMIT_UNKNOWN);
        sw_abandon(c);
        return -1;
    }

    return 0;
}

static int sw_run_core(smartwire_conn *c, const char *sql, int internal)
{
    if (sw_send_query(c, sql, internal)) return -1;
    sw_rd rd;
    memset(&rd, 0, sizeof rd);
    rd.sql = sql;
    rd.late_first = c->late_possible;       /* (#1065) */
    c->late_possible = 0;
    return sw_read_answer(c, &rd);
}

/* (#816) Read the answer of the statement that sw_send_query() sent.
 * Non-stream mode: read to ReadyForQuery; returns 0, or -1 with c->err set.
 * Stream mode (rd->stream): also return 1 when the row descriptor of the
 * stream arrives and after each row, so that the caller reads the socket
 * only as fast as it takes rows. All state of the read is in *rd, so the
 * next call goes on where this one stopped. */
/* (#816) Drop the result being read, but never the row set of a stream:
 * the stream owns it, and the caller may still read its column names. */
static void sw_rd_free_res(sw_rd *rd)
{
    if (rd->res != rd->sres) smartwire_result_free(rd->res);
    rd->res = NULL;
}

/* (#948, #1005) Record a client decode error of one value (SQLSTATE 22021),
 * after its frame was read whole. The caller drops the row; this drops the
 * result and every later row, and the reader goes on to ReadyForQuery, so
 * the connection stays in step. The decode error alone never fails an open
 * transaction: the server ran the statement without an error. A server
 * error that follows comes first in the text and fails the transaction (see
 * the 'E' branch). */
#define SW_NUTF8_HINT "the server sends this type as UTF-8, so the stored data " \
                      "is not valid UTF-8"
#define SW_JSON_HINT "json_encoding is utf8; set it to auto (the default) or latin9 " \
                     "to read a value that the server keeps in LATIN9"
static void sw_rd_decode_error(smartwire_conn *c, sw_rd *rd, int col, const char *cname,
                               const char *what, int bad_byte, size_t bad_off,
                               const char *hint)
{
    char msg[512];
    snprintf(msg, sizeof msg, "invalid character data (SQLSTATE 22021): column %d (%s): "
             "the bytes of %s are not valid UTF-8 (byte 0x%02x at byte offset %zu); %s",
             col, cname, what, bad_byte, bad_off, hint);
    if (!rd->have_err) rd->enc_err = 1;
    sw_stmt_error(c, &rd->have_err, "%s", msg);
    sw_rd_free_res(rd);
    rd->skip_rows = 1;
}

static int sw_read_answer(smartwire_conn *c, sw_rd *rd)
{
    const char *sql = rd->sql;
    for (;;) {
        int r = read_byte(c);
        if (r < 0) goto fail;
        unsigned char marker[4];
        if (read_n(c, marker, 4)) goto fail;            /* marker follows every byte */
        int first_msg = !rd->seen_msg;                  /* (#1065) */
        rd->seen_msg = 1;

        if (r == 'Z') {                                 /* ReadyForQuery: len 0 + body */
            int32_t len;
            unsigned char *body = read_body(c, &len);
            if (!body) goto fail;
            free(body);
            /* (#1065) The 'Z' of a late cancel answer: the answer of this
             * statement comes after it. */
            if (rd->late_skip_z) { rd->late_skip_z = 0; continue; }
            sw_mark_answered(c);    /* a held cancel is void; nothing more is sent */
            if (rd->unload) { fclose(rd->unload); rd->unload = NULL; }
            ext_unl_finish(c, rd->have_err || c->ext_refused);   /* (#862) */
            /* (#292) The load failed on the client and the server has now
             * answered to its end: the error is the local reason plus the
             * server text, and the session stays open. An open transaction
             * is failed. */
            int load_failed_now = 0;
            if (c->ext_load_failed) {
                char local[512];
                snprintf(local, sizeof local, "%s", c->ext_load_local);
                nz_set_err(c, "%s; server: %s", local,
                           c->ext_load_srv[0] ? c->ext_load_srv : "no error text");
                c->ext_load_failed = 0;
                load_failed_now = rd->have_err = 1;
                if (c->in_tx) c->tx_failed = 1;
            }
            /* (B2) An 'x' with no 'E': the statement was stopped and must not
             * read as success. */
            if (rd->parser_abort && !rd->have_err) {
                nz_set_err(c, "external table: cancelled by server (parser abort)");
                rd->have_err = 1;
                if (c->in_tx) c->tx_failed = 1;
            }
            /* (#816) The row set of a stream stays with the stream. */
            if (rd->res && rd->res == rd->sres) rd->res = NULL;
            /* A statement with rows but no tag still counts (not seen live). */
            if (rd->res) {
                if (rd->have_err) sw_rd_free_res(rd);
                else if (results_push(c, rd->res)) {
                    sw_rd_free_res(rd); rd->res = NULL;
                    nz_set_err(c, "out of memory"); return -1;
                }
                rd->res = NULL;
            }
            /* GH #5: the server is ready again, so the connection is back in
             * sync and a recorded containment refusal can now be surfaced as
             * the statement's failure. */
            if (c->ext_refused) {
                c->ext_refused = 0;
                if (load_failed_now || rd->parser_abort) {
                    char ref[256];
                    snprintf(ref, sizeof ref, "%.250s", c->ext_refused_err);
                    sw_err_append(c, "; also: %s", ref);
                }
                else
                    nz_set_err(c, "%s", c->ext_refused_err);
                return -1;
            }
            /* (#153 review) The server answered COMMIT itself with an error
             * while the transaction is still open by our tags. NPS (like
             * PostgreSQL) ends the transaction there; follow JDBC #140 and
             * send ROLLBACK, so client and server agree that it is over. A
             * failed ROLLBACK closes the connection (rule F). */
            if (rd->have_err && c->in_tx && !c->closed && sw_first_keyword_is(sql, "COMMIT")) {
                char why[512];
                snprintf(why, sizeof why, "%s", c->err);
                int rbrc = sw_run_ex(c, "ROLLBACK", 1);
                results_clear(c);
                nz_set_err(c, "%s; the transaction is rolled back%s", why,
                           rbrc ? " (the ROLLBACK failed; connection closed)" : "");
                c->in_tx = 0;
                c->tx_failed = 0;
            }
            return rd->have_err ? -1 : 0;
        } else if (r == 'I') {
            /* (#153) EmptyQueryResponse. Live NPS 7.2 and 11.2 frame it like
             * every other message: marker, int32 length 1, one NUL byte, and
             * then 'Z' follows. The old code returned here and left the body
             * and the 'Z' in the stream, so every later call read the answer
             * of the call before it. It gives no result. */
            int32_t len;
            unsigned char *body = read_body(c, &len);
            if (!body) goto fail;
            free(body);
        } else if (r == 'T') {                          /* row descriptor */
            int32_t len;
            unsigned char *body = read_body(c, &len);
            if (!body) goto fail;
            /* (#816) A stream hands out the rows of ONE statement. A second
             * row-returning statement in the same SQL text fails the stream:
             * its rows are read and dropped, so the connection stays in step.
             * smartwire_stream_close() drops every row set that comes. */
            if (rd->discard || (rd->stream && rd->sres && !rd->res)) {
                free(body);
                if (!rd->discard)
                    sw_stmt_error(c, &rd->have_err, "%s", "a stream reads the rows of one "
                                  "statement, but the SQL text has a second statement that "
                                  "returns rows; use smartwire_query_multi()");
                rd->skip_rows = 1;
                continue;
            }
            if (!rd->res && !(rd->res = result_new())) {
                free(body); nz_set_err(c, "out of memory"); goto fail;
            }
            /* (#36) Every count, name and fixed field comes from the wire and
             * is checked against the body length before it is read. Rows that
             * already exist were allocated for the current ncols, and
             * smartwire_result_free walks ncols per row, so the column count
             * must not change once a row exists. */
            if (rd->res->nrows || (rd->res == rd->sres && rd->rows_out)) {
                free(body);
                nz_set_err(c, "protocol error: row descriptor 'T' after %d row(s)",
                           rd->res->nrows);
                goto fail;
            }
            if (len < 2) {
                free(body);
                nz_set_err(c, "protocol error: row descriptor 'T' of %d bytes", len);
                goto fail;
            }
            int n = (body[0] << 8) | body[1];
            for (int k = 0; k < rd->res->ncols; k++) free(rd->res->names[k]);
            free(rd->res->names); free(rd->res->oids);
            rd->res->names = NULL; rd->res->oids = NULL; rd->res->ncols = 0;
            if (n) {
                rd->res->names = calloc((size_t)n, sizeof(char *));
                rd->res->oids = calloc((size_t)n, sizeof(int32_t));
                if (!rd->res->names || !rd->res->oids) {
                    free(body); nz_set_err(c, "out of memory"); goto fail;
                }
            }
            rd->res->ncols = n;                   /* names[] is NULL-filled: free-safe */
            size_t off = 2, blen = (size_t)len;
            for (int i = 0; i < n; i++) {
                const unsigned char *nul = memchr(body + off, 0, blen - off);
                /* oid, typlen, atttypmod, fmt = 4 + 2 + 4 + 1 bytes after the name */
                if (!nul || blen - ((size_t)(nul - body) + 1) < 11) {
                    free(body);
                    nz_set_err(c, "protocol error: row descriptor 'T' declares %d "
                                  "columns but its %d-byte body ends at column %d",
                               n, len, i + 1);
                    goto fail;
                }
                rd->res->names[i] = strdup((const char *)body + off);
                if (!rd->res->names[i]) { free(body); nz_set_err(c, "out of memory"); goto fail; }
                off = (size_t)(nul - body) + 1;
                rd->res->oids[i] = be32(body + off);
                off += 4 + 2 + 4 + 1;
            }
            free(body);
            /* (#816) The columns of the stream are known: give control back
             * to smartwire_stream_open() before any row is read. */
            if (rd->stream && !rd->sres) { rd->sres = rd->res; return 1; }
        } else if ((r == 'D' || r == 'Y') && (rd->discard || rd->skip_rows)) {
            /* (#816) Rows that nobody reads: read each frame and drop it, so
             * the memory stays flat while the stream is drained. */
            int32_t len;
            unsigned char *body = read_body(c, &len);
            if (!body) goto fail;
            free(body);
        } else if (r == 'D') {                          /* PG-style row */
            /* (#153 review) Rows need the column count of a row descriptor.
             * A row without one is a broken stream (rule F), never a result. */
            if (!rd->res) {
                nz_set_err(c, "protocol error: data row 'D' before a row descriptor 'T'");
                goto fail;
            }
            int32_t len;
            unsigned char *body = read_body(c, &len);
            if (!body) goto fail;
            int n = rd->res->ncols;
            size_t blen = (size_t)len, bml = ((size_t)n + 7) / 8;
            /* (#36) the null bitmap must fit before any bit of it is read */
            if (blen < bml) {
                free(body);
                nz_set_err(c, "protocol error: data row 'D' of %d bytes cannot hold "
                              "the null bitmap for %d columns", len, n);
                goto fail;
            }
            const unsigned char *bm = body;
            size_t off = bml;
            char **row = calloc(n ? (size_t)n : 1, sizeof(char *));
            if (!row) { free(body); nz_set_err(c, "out of memory"); goto fail; }
            /* (#663) A VARBINARY value decodes to bytes, so it needs a byte
             * length (it can hold a NUL). Allocate lens only for such rows. */
            size_t *tlens = NULL;
            for (int i = 0; i < n; i++)
                if (rd->res->oids[i] == 2568 || rd->res->oids[i] == 2569) {
                    tlens = calloc((size_t)n, sizeof(size_t));
                    if (!tlens) { free(row); free(body); nz_set_err(c, "out of memory"); goto fail; }
                    break;
                }
            for (int i = 0; i < n; i++) {
                int present = (bm[i / 8] >> (7 - i % 8)) & 1;
                if (!present) continue;                 /* stays NULL = SQL NULL */
                /* Wire-supplied length: incl < 4 underflowed the size_t
                 * arithmetic below, and an oversized value read past the
                 * message body -- hostile-server heap corruption. The 4 length
                 * bytes themselves must also be inside the body (#36). */
                int32_t incl = blen - off >= 4 ? be32(body + off) : -1;
                if (incl < 4 || (size_t)(incl - 4) > blen - off - 4) {
                    for (int k = 0; k < i; k++) free(row[k]);
                    free(row); free(tlens); free(body);
                    nz_set_err(c, "row value length %d out of range", incl);
                    goto fail;
                }
                off += 4;
                /* on our UTF-8 session every 'D'-format value is UTF-8 */
                /* (#1005) ... so a value that is not valid UTF-8 must fail
                 * the statement, never reach the caller as it came. The
                 * frame is read whole: record the error, drop this row and
                 * read on to ReadyForQuery, as for a dbos tuple. VARBINARY
                 * text is X'<hex>', so it is ASCII, and its own check below
                 * gives the better error. */
                /* (#1063, session-settings 9.11) JSON (2652), JSONB (2653)
                 * and JSONPATH (2654) have no fixed encoding, also in a
                 * text row (measured on NPS 11.2): decode them by the JSON
                 * rule, which gives 22021 only when json_encoding is utf8. */
                int is_json = rd->res->oids[i] >= 2652 && rd->res->oids[i] <= 2654;
                if (is_json) {
                    nz_buf jb = {0};
                    size_t jat = 0; int jbyte = 0;
                    int jerr = sw_json_decode(c->json_enc, &jb, body + off, (size_t)incl - 4,
                                              &jat, &jbyte);
                    if (jerr == DBOS_NUTF8) {
                        char cn[132];
                        sw_utf8_cut(cn, sizeof cn, rd->res->names && rd->res->names[i]
                                                   ? rd->res->names[i] : "?");
                        free(jb.p);
                        for (int k = 0; k < i; k++) free(row[k]);
                        free(row); free(tlens); free(body);
                        sw_rd_decode_error(c, rd, i + 1, cn, "a JSON, JSONB or JSONPATH value",
                                           jbyte, jat, SW_JSON_HINT);
                        goto next_msg;
                    }
                    if (jerr || !(row[i] = jb.p ? jb.p : strdup(""))) {
                        free(jb.p);
                        for (int k = 0; k < i; k++) free(row[k]);
                        free(row); free(tlens); free(body); nz_set_err(c, "out of memory"); goto fail;
                    }
                    if (tlens) tlens[i] = jb.len;
                    off += (size_t)incl - 4;
                    continue;
                }
                if (rd->res->oids[i] != 2568 && rd->res->oids[i] != 2569) {
                    size_t at = sw_utf8_bad_at(body + off, (size_t)incl - 4);
                    if (at < (size_t)incl - 4) {
                        char cn[132];
                        sw_utf8_cut(cn, sizeof cn, rd->res->names && rd->res->names[i]
                                                   ? rd->res->names[i] : "?");
                        int bb = body[off + at];
                        for (int k = 0; k < i; k++) free(row[k]);
                        free(row); free(tlens); free(body);
                        sw_rd_decode_error(c, rd, i + 1, cn, "a text-format value", bb, at,
                                           SW_NUTF8_HINT);
                        goto next_msg;
                    }
                }
                row[i] = malloc((size_t)incl - 3);
                if (!row[i]) {
                    for (int k = 0; k < i; k++) free(row[k]);
                    free(row); free(tlens); free(body); nz_set_err(c, "out of memory"); goto fail;
                }
                memcpy(row[i], body + off, (size_t)incl - 4);
                row[i][incl - 4] = 0;
                off += (size_t)incl - 4;
                size_t vlen = (size_t)incl - 4;
                /* (#663) The text row path (a query with no FROM) must give
                 * the value the table path gives for the same type. NPS sends
                 * BOOLEAN as t/f and VARBINARY as the text X'00FF'. */
                if (rd->res->oids[i] == 16 && vlen == 1 && (row[i][0] == 't' || row[i][0] == 'f')) {
                    const char *w = row[i][0] == 't' ? "true" : "false";
                    char *nv = realloc(row[i], strlen(w) + 1);
                    if (!nv) {
                        for (int k = 0; k <= i; k++) free(row[k]);
                        free(row); free(tlens); free(body); nz_set_err(c, "out of memory"); goto fail;
                    }
                    row[i] = nv; strcpy(row[i], w); vlen = strlen(w);
                } else if (rd->res->oids[i] == 2568 || rd->res->oids[i] == 2569) {
                    /* Wrong bytes must never look like data: a text that is
                     * not X'<hex>' is a protocol error. */
                    size_t hl = vlen >= 3 ? vlen - 3 : 0;
                    int ok = vlen >= 3 && (row[i][0] == 'X' || row[i][0] == 'x') &&
                             row[i][1] == '\'' && row[i][vlen - 1] == '\'' && hl % 2 == 0;
                    for (size_t k = 0; ok && k < hl; k++) {
                        char h = row[i][2 + k];
                        ok = (h >= '0' && h <= '9') || (h >= 'a' && h <= 'f') || (h >= 'A' && h <= 'F');
                    }
                    if (!ok) {
                        for (int k = 0; k <= i; k++) free(row[k]);
                        free(row); free(tlens); free(body);
                        nz_set_err(c, "protocol error: VARBINARY text value is not X'<hex>'");
                        goto fail;
                    }
                    for (size_t k = 0; k < hl / 2; k++) {
                        unsigned v = 0;
                        for (int q = 0; q < 2; q++) {
                            char h = row[i][2 + 2 * k + (size_t)q];
                            v = v * 16 + (unsigned)(h <= '9' ? h - '0' : (h | 32) - 'a' + 10);
                        }
                        row[i][k] = (char)v;
                    }
                    vlen = hl / 2;
                    row[i][vlen] = 0;
                }
                if (tlens) tlens[i] = vlen;
            }
            if (tlens)   /* a NULL cell has length -1 by value_len, not this array */
                for (int i = 0; i < n; i++) if (!row[i]) tlens[i] = 0;
            /* (#816) A stream keeps only the row the caller reads now. */
            if (rd->res == rd->sres) result_clear_rows(rd->res);
            if (result_add_row(rd->res, row, tlens)) {
                for (int k = 0; k < n; k++) free(row[k]);
                free(row); free(tlens); free(body); nz_set_err(c, "out of memory"); goto fail;
            }
            free(body);
            if (rd->res == rd->sres) { rd->rows_out++; return 1; }
        } else if (r == 'X') {                          /* dbos descriptor */
            int32_t len;
            unsigned char *body = read_body(c, &len);
            if (!body) goto fail;
            int perr = dbos_parse(&c->dbos, body, len);
            free(body);
            if (perr) { nz_set_err(c, "malformed dbos descriptor 'X' (or out of memory)"); goto fail; }
            c->dbos.cv_enc = c->cv_enc;                 /* (#948) dbos_parse zeroes it */
            c->dbos.json_enc = c->json_enc;             /* (#1063) */
        } else if (r == 'Y') {                          /* dbos data tuple */
            if (!rd->res) {                                 /* (#153 review), as 'D' */
                nz_set_err(c, "protocol error: dbos tuple 'Y' before a row descriptor 'T'");
                goto fail;
            }
            int32_t len;
            unsigned char *body = read_body(c, &len);
            if (!body) goto fail;
            if (!c->dbos.ftype) {
                free(body);
                nz_set_err(c, "'Y' before 'X'");
                goto fail;
            }
            /* (#36) [int32 recLen][record]: the record is whatever the body
             * holds after the length word, and every null bit, offset and
             * varying length the descriptor or the record names is checked
             * against it before the byte is read. */
            if (len < 4) {
                free(body);
                nz_set_err(c, "protocol error: dbos tuple 'Y' of %d bytes", len);
                goto fail;
            }
            const unsigned char *rec = body + 4;        /* skip int32 recLen */
            size_t rlen = (size_t)len - 4;
            int n = rd->res->ncols;
            char **row = calloc(n ? (size_t)n : 1, sizeof(char *));
            size_t *lens = calloc(n ? (size_t)n : 1, sizeof(size_t));
            if (!row || !lens) { free(row); free(lens); free(body); nz_set_err(c, "out of memory"); goto fail; }
            int lim = n < c->dbos.num_fields ? n : c->dbos.num_fields;
            int enc_err = 0;                            /* (#948) */
            for (int i = 0; i < lim; i++) {
                int ph = c->dbos.fphys[i];
                int isnull = 0;
                if (c->dbos.nulls_allowed) {
                    if (ph < 0 || !rec_has(rlen, 2 + (size_t)ph / 8, 1)) {
                        for (int k = 0; k < i; k++) free(row[k]);
                        free(row); free(lens); free(body);
                        nz_set_err(c, "protocol error: dbos tuple 'Y' null bit for "
                                      "field %d (physical %d) is outside its "
                                      "%zu-byte record", i + 1, ph, rlen);
                        goto fail;
                    }
                    isnull = (rec[2 + ph / 8] >> (ph % 8)) & 1;
                }
                if (isnull) continue;
                nz_buf vb = {0};
                int derr = dbos_decode_field(&c->dbos, rec, rlen, i, &vb);
                if (derr == DBOS_ENC || derr == DBOS_NUTF8) {
                    /* (#948) The bytes are not valid in char_varchar_encoding.
                     * (#1005) Or an NCHAR, NVARCHAR, JSON or other-type
                     * value is not valid UTF-8.
                     * The frame was read whole, so the stream is in step:
                     * record the error, drop this row and every later row,
                     * and read on to ReadyForQuery. A return here would leave
                     * the rest of the answer in the socket, and a close here
                     * aborts a running query (NPS 7.2 then restarts). */
                    char cn[132];
                    sw_utf8_cut(cn, sizeof cn,
                                i < rd->res->ncols && rd->res->names && rd->res->names[i]
                                ? rd->res->names[i] : "?");
                    if (derr == DBOS_ENC)
                        sw_rd_decode_error(c, rd, i + 1, cn,
                                           c->dbos.ftype[i] == T_UNKNOWN
                                           ? "an untyped text value (type 18)"
                                           : "a CHAR or VARCHAR value",
                                           c->dbos.bad_byte, c->dbos.bad_off,
                                           "set char_varchar_encoding to the encoding of "
                                           "the database");
                    else
                        sw_rd_decode_error(c, rd, i + 1, cn, sw_ntype_phrase(c->dbos.ftype[i]),
                                           c->dbos.bad_byte, c->dbos.bad_off,
                                           c->dbos.ftype[i] == T_JSON || c->dbos.ftype[i] == T_JSONB ||
                                           c->dbos.ftype[i] == T_JSONPATH ? SW_JSON_HINT
                                                                          : SW_NUTF8_HINT);
                    free(vb.p);
                    for (int k = 0; k < i; k++) free(row[k]);
                    free(row); free(lens); free(body);
                    enc_err = 1;
                    break;
                }
                if (derr) {
                    free(vb.p);
                    for (int k = 0; k < i; k++) free(row[k]);
                    free(row); free(lens); free(body);
                    if (derr == DBOS_RANGE)
                        nz_set_err(c, "protocol error: dbos tuple 'Y' field %d "
                                      "(type %d) runs past the end of its %zu-byte "
                                      "record", i + 1, c->dbos.ftype[i], rlen);
                    else
                        nz_set_err(c, "out of memory");
                    goto fail;
                }
                row[i] = vb.p ? vb.p : strdup("");
                lens[i] = vb.p ? vb.len : 0;
            }
            if (enc_err) continue;          /* (#948) read on to 'Z' */
            if (rd->res == rd->sres) result_clear_rows(rd->res);     /* (#816) */
            if (result_add_row(rd->res, row, lens)) {
                for (int k = 0; k < n; k++) free(row[k]);
                free(row); free(lens); free(body); nz_set_err(c, "out of memory"); goto fail;
            }
            free(body);
            if (rd->res == rd->sres) { rd->rows_out++; return 1; }
        } else if (r == 'C') {                          /* CommandComplete tag */
            int32_t len;
            unsigned char *body = read_body(c, &len);
            if (!body) goto fail;
            const char *tag = (const char *)body;
            ext_unl_forget(c);   /* (#862) this statement is complete: its file is a result */
            /* (#153) Transaction state follows the tags, in stream order, so
             * "BEGIN; SELECT 1/0" ends with an open, failed transaction.
             * BEGIN WORK, COMMIT WORK and ROLLBACK WORK give the bare tags. */
            if (strcmp(tag, "BEGIN") == 0) { c->in_tx = 1; c->tx_failed = 0; }
            else if (strcmp(tag, "COMMIT") == 0 || strcmp(tag, "ROLLBACK") == 0) {
                c->in_tx = 0; c->tx_failed = 0;
            }
            /* (#251) The first tag answers the first statement. A COMMIT
             * answered with ROLLBACK was rolled back (a server-side abort
             * the client did not see): it must never read as success. */
            int first_tag = rd->ntags++ == 0;
            if (first_tag && strcmp(tag, "ROLLBACK") == 0 && sw_is_commit(sql)) {
                sw_stmt_error(c, &rd->have_err, "%s", SW_COMMIT_ROLLED_BACK);
                sw_rd_free_res(rd); rd->res = NULL;
                free(body);
                rd->ignored[0] = 0;
                continue;
            }
            /* (#282) NPS 7.2 and 11.2 answer the COMMIT of a transaction that
             * the server aborted with the tag COMMIT and the notice
             * "transaction is aborted, COMMIT ignored; now accepting
             * queries", and roll back. The tag alone reads as success, so
             * the notice of THIS statement decides. */
            if (strcmp(tag, "COMMIT") == 0 && rd->ignored[0]) {
                sw_stmt_error(c, &rd->have_err, SW_COMMIT_IGNORED, rd->ignored);
                sw_rd_free_res(rd); rd->res = NULL;
                free(body);
                rd->ignored[0] = 0;
                continue;
            }
            rd->ignored[0] = 0;
            if (strcmp(tag, "*ABORT STATE*") == 0) {
                /* The server ignored this statement: it must never read as
                 * success. Normally refused before the send (tx_failed); this
                 * catches a failed transaction the client did not see. */
                c->in_tx = 1; c->tx_failed = 1;
                sw_stmt_error(c, &rd->have_err, "the server ignored the statement: %s",
                              SW_ABORTED_MSG);
                sw_rd_free_res(rd); rd->res = NULL;
                free(body);
                continue;
            }
            if (!rd->res && !(rd->res = result_new())) {
                free(body); nz_set_err(c, "out of memory"); goto fail;
            }
            long long v;
            if (sscanf(tag, "INSERT %*d %lld", &v) == 1)
                rd->res->update_count = v;
            else if (sscanf(tag, "UPDATE %lld", &v) == 1 ||
                     sscanf(tag, "DELETE %lld", &v) == 1)
                rd->res->update_count = v;
            rd->res->tag = (char *)body;                    /* the result owns it */
            /* (#816) The tag of the stream's statement stays on the stream. */
            if (rd->res == rd->sres) { rd->res = NULL; continue; }
            /* After a statement error the server runs nothing more (live: "SELECT
             * 1; SELECT 1/0; SELECT 3" gives T D C E Z), but never let a
             * later result pass as part of a failed call. */
            if (rd->have_err) sw_rd_free_res(rd);
            else if (results_push(c, rd->res)) {
                sw_rd_free_res(rd); rd->res = NULL;
                nz_set_err(c, "out of memory"); goto fail;
            }
            rd->res = NULL;
        } else if (r == 'E') {
            /* Server error. Keep reading to ReadyForQuery BEFORE returning, or
             * the connection desyncs one message per statement (found live).
             * The loop does that, and it keeps the notices on the way. */
            int32_t len;
            unsigned char *body = read_body(c, &len);
            if (!body) goto fail;
            char *nl = (char *)body;
            nl[strcspn(nl, "\r\n")] = 0;
            /* (#1065, session-settings 9.10.1) The late answer of a cancel
             * that crossed the answer of the statement before: it is the
             * first message here, no cancel went out for THIS statement,
             * and a transaction is open. The server aborted the
             * transaction. Read the 'E' and its 'Z', then the real answer
             * of this statement. Nothing of this statement may read as
             * success, and a COMMIT is rolled back (40000). ROLLBACK is
             * what the caller needs now: it runs with no error. */
            if (first_msg && rd->late_first && c->in_tx && c->q && !c->q->cancel_sent &&
                atomic_load(&c->cancel_epoch) == c->q->start_epoch &&
                sw_contains_ci(nl, "Query was cancelled")) {
                rd->late_skip_z = 1;
                c->tx_failed = 1;
                if (!sw_first_keyword_is(sql, "ROLLBACK")) {
                    sw_note_server_error(c, nl);
                    sw_stmt_error(c, &rd->have_err, "%s",
                                  sw_is_commit(sql) ? SW_LATE_COMMIT : SW_LATE_ABORTED);
                }
                free(body);
                continue;
            }
            if (c->q && sw_is_cancel_text(nl)) c->q->saw_cancel_err = 1;
            /* (#948) A client decode error came first. The server error
             * is the real state (the server ends the statement, and in a
             * transaction it fails the transaction), so the server text and
             * its SQLSTATE come first and the decode error follows. The
             * caller must never see only a client error here. */
            int after_enc = rd->enc_err && !c->ext_load_failed;
            if (!rd->have_err || after_enc) sw_note_server_error(c, nl);      /* (#817) */
            /* (#292) After our load ERROR frame, this is the server's own
             * text. The local reason stays first in the error; the two
             * join at 'Z'. */
            if (c->ext_load_failed) {
                if (!c->ext_load_srv[0])
                    snprintf(c->ext_load_srv, sizeof c->ext_load_srv, "%s", nl);
            } else if (after_enc) {
                char cl[400];                   /* the decode error fits */
                sw_utf8_cut(cl, sizeof cl, c->err);
                nz_set_err(c, "%s", nl);
                sw_err_append(c, "; also: %s", cl);
                rd->enc_err = 0;
            } else
                sw_stmt_error(c, &rd->have_err, "%s", nl);
            free(body);
            if (c->in_tx) c->tx_failed = 1;             /* (#153) */
            rd->ignored[0] = 0;                             /* (#282) */
            /* The failed statement's partial rows are not a result. */
            sw_rd_free_res(rd); rd->res = NULL;
        } else if (r == 'N') {                          /* (#153) NoticeResponse */
            int32_t len;
            unsigned char *body = read_body(c, &len);
            if (!body) goto fail;
            notice_add(c, (const char *)body);          /* text up to its NUL */
            if (sw_contains_ci((const char *)body, "COMMIT ignored")) {
                snprintf(rd->ignored, sizeof rd->ignored, "%s", (const char *)body);
                rd->ignored[strcspn(rd->ignored, "\r\n")] = 0;
            }
            free(body);
        } else if (r == 'P' || r == 'L') {              /* portal/log */
            int32_t len;
            unsigned char *body = read_body(c, &len);
            if (!body) goto fail;
            free(body);
        /* ---- external-table data channel (REMOTESOURCE 'odbc') ---------- */
        } else if (r == 'u') {
            rd->unload = ext_unload_init(c);
            if (!rd->unload) goto fail;
        } else if (r == 'U') {
            if (!rd->unload) { nz_set_err(c, "'U' before 'u'"); goto fail; }
            int uerr = ext_unload_data(c, rd->unload);
            rd->unload = NULL;                              /* closed by handler */
            if (uerr) goto fail;
        } else if (r == 'l') {
            if (ext_load_file(c)) goto fail;
        } else if (r == 'x') {
            unsigned char skip[4];
            if (read_n(c, skip, 4)) goto fail;
            /* (#292) The answer to our load ERROR frame is 'x', 'e', 'E',
             * 'Z': read on, the session stays open. */
            if (c->ext_load_failed) continue;
            /* (B2) The server ends the statement itself: 'e' (logs), 'E' (the
             * reason), 'Z'. Read on to 'Z', keep the server's error and the
             * connection. No cancel: a cancel after the end of the answer
             * would hit the next statement (#1065). A silent server still
             * gets the drain deadline (cancel at half, close at the end). */
            rd->parser_abort = 1;
            if (c->q && !c->q->drain_at) c->q->drain_at = sw_now_ms() + sw_drain_ms;
            continue;
        } else if (r == 'e') {
            if (ext_receive_log(c)) goto fail;
        } else if (sw_is_framed_type(r)) {
            /* (#264) A length-framed type that has no place in an answer
             * (BackendKeyData 'K'): read it whole, so the stream stays in
             * step for the drain. */
            int32_t len;
            unsigned char *body = read_body(c, &len);
            if (!body) goto fail;
            free(body);
            nz_set_err(c, "unexpected message type 0x%02x", r);
            rd->at_boundary = 1;
            goto fail;
        } else {
            /* Its frame is not known: the position is lost. */
            nz_set_err(c, "unexpected message type 0x%02x", r);
            goto fail;
        }
    next_msg: ;     /* (#1005) a decode error in a 'D' row: read on */
    }

fail:
    /* An I/O or protocol failure before 'Z': the stream position is unknown,
     * so no result of this call is trustworthy, and the next call would read
     * the rest of this answer as its own. Close the connection (#153). */
    if (rd->unload) fclose(rd->unload);
    ext_unl_finish(c, 1);   /* (#862) */
    sw_rd_free_res(rd);
    results_clear(c);
    /* (#292) The answer to the failed load did not end well: keep the local
     * reason in front of what went wrong. */
    if (c->ext_load_failed) {
        char was[512];
        snprintf(was, sizeof was, "%s", c->err);
        nz_set_err(c, "%s; %s", c->ext_load_local, was);
        c->ext_load_failed = 0;
    }
    /* (#264) Never close while the server may still run the statement:
     * at a boundary cancel and drain; else cancel, then close. */
    /* (#251) The COMMIT may or may not have taken effect: never report it
     * as rolled back (or as committed). */
    if (sw_is_commit(sql)) sw_err_prefix(c, SW_COMMIT_UNKNOWN);
    if (rd->at_boundary && sw_recover(c) == 0) return -1;
    sw_abandon(c);
    return -1;
}

/* (#153 review) Start of every public query call, BEFORE any refusal: a
 * refused call must not leave the notices, results or error of the call
 * before it readable as its own. Returns -2 for a re-entrant call from a
 * notice callback (nothing is changed: the running call owns the state). */
/* (#488) The library sets DateStyle ISO at connect and parses ISO date text
 * only. After a SQL SET DATESTYLE the server sends dates in another text
 * form, and the reads fail or give wrong values. The connect bootstrap sends
 * this exact string (pointer compare), every other SET DATESTYLE is refused
 * before the send. */
/* (#1024) The client version that the session announces. NPS compares the
 * number: JSON needs 11.0.10, JSONB 11.1.0, JSONPATH 11.2 (measured on NPS
 * 11.2, 2026-12-11). The Go driver sends the same text. */
static const char SW_CLIENT_VERSION_SQL[] = "SET CLIENT_VERSION = 'Release 12.0.5.0'";
static const char SW_ISO_DATESTYLE[] = "set DateStyle to 'ISO'";

static size_t sw_skip_blank(const char *q, size_t i, size_t n)
{
    while (i < n) {
        if (isspace((unsigned char)q[i]) || q[i] == ';') i++;
        else if (q[i] == '-' && q[i + 1] == '-') { i += strcspn(q + i, "\r\n"); }   /* CR or LF ends it */
        else if (q[i] == '/' && q[i + 1] == '*') { const char *e = sw_block_comment_end(q + i); i = e ? (size_t)(e - q) : n; }
        else break;
    }
    return i;
}

static size_t sw_word(const char *q, size_t i, size_t n, char *w, size_t wl)
{
    size_t k = 0;
    i = sw_skip_blank(q, i, n);
    while (i < n && (isalnum((unsigned char)q[i]) || q[i] == '_')) {
        if (k + 1 < wl) w[k++] = (char)toupper((unsigned char)q[i]);
        i++;
    }
    w[k] = 0;
    return i;
}

/* The parameter name after SET: a plain word, or a double-quoted name read by
 * its content ("" is one quote). NPS accepts SET "DATESTYLE" and SET
 * "datestyle" (live, 7.2 and 11.2), so the guard reads the content, not the
 * spelling. w is upper case. */
static size_t sw_word_q(const char *q, size_t i, size_t n, char *w, size_t wl)
{
    i = sw_skip_blank(q, i, n);
    if (i < n && q[i] == '"') {
        size_t k = 0;
        i++;
        while (i < n) {
            if (q[i] == '"') { if (i + 1 < n && q[i + 1] == '"') { i++; } else { i++; break; } }
            if (k + 1 < wl) w[k++] = (char)toupper((unsigned char)q[i]);
            i++;
        }
        w[k] = 0;
        return i;
    }
    return sw_word(q, i, n, w, wl);
}

/* Runs test(q, i, n) at the start of each statement of q. Statements split
 * at a ';' outside literals, quoted identifiers and comments. Returns 1 when
 * test returns 1 for a statement. */
typedef int (*sw_stmt_test)(const char *q, size_t i, size_t n);
static int sw_any_statement(const char *q, sw_stmt_test test)
{
    size_t n = strlen(q), i = 0;
    int start = 1;
    while (i < n) {
        if (start) {
            i = sw_skip_blank(q, i, n);
            if (i >= n) return 0;
            start = 0;
            if (test(q, i, n)) return 1;
        }
        char ch = q[i];
        if (ch == '\'' || ch == '"') {
            size_t j = i + 1;
            while (j < n) {
                if (q[j] == ch) { if (q[j + 1] == ch) { j += 2; continue; } break; }
                j++;
            }
            i = j + 1;
        } else if (ch == ';') { start = 1; i++; }
        else if (ch == '-' && q[i + 1] == '-') { i += strcspn(q + i, "\r\n"); }   /* CR or LF ends it */
        else if (ch == '/' && q[i + 1] == '*') { const char *e = sw_block_comment_end(q + i); i = e ? (size_t)(e - q) : n; }
        else i++;
    }
    return 0;
}

/* The statement at q[i] is SET [SESSION | LOCAL] DATESTYLE. */
static int sw_test_datestyle(const char *q, size_t i, size_t n)
{
    char w[16];
    size_t j = sw_word(q, i, n, w, sizeof w);
    if (strcmp(w, "SET") == 0) {
        j = sw_word_q(q, j, n, w, sizeof w);
        if (strcmp(w, "SESSION") == 0 || strcmp(w, "LOCAL") == 0) sw_word_q(q, j, n, w, sizeof w);
        if (strcmp(w, "DATESTYLE") == 0) return 1;
    }
    return 0;
}
static int sw_sets_datestyle(const char *q) { return sw_any_statement(q, sw_test_datestyle); }

/* The statement at q[i] ends the transaction: COMMIT, END, ROLLBACK, ABORT. */
static int sw_test_tx_end(const char *q, size_t i, size_t n)
{
    char w[16];
    sw_word(q, i, n, w, sizeof w);
    return strcmp(w, "COMMIT") == 0 || strcmp(w, "END") == 0 ||
           strcmp(w, "ROLLBACK") == 0 || strcmp(w, "ABORT") == 0;
}
static int sw_ends_transaction(const char *q) { return sw_any_statement(q, sw_test_tx_end); }

#define SW_STREAM_BUSY "a stream is open on this connection: read it to the end " \
                       "or call smartwire_stream_close() first; nothing was sent"

static int sw_begin_call(smartwire_conn *c, const char *sql)
{
    if (c->busy) return -2;
    /* (#816) Refuse before anything is cleared: the stream still owns the
     * notices and the socket. */
    if (c->stream) { nz_set_err(c, "%s", SW_STREAM_BUSY); return -1; }
    c->err[0] = 0;
    c->update_count = -1;
    results_clear(c);
    notices_clear(c);
    if (!sql) { nz_set_err(c, "SQL text is NULL: nothing was sent"); return -1; }
    /* (B1) Inside smartwire_transaction() only the library ends the transaction.
     * A COMMIT or ROLLBACK of the caller would end it under the block, and
     * the block would then report a commit that never happened. */
    if (c->in_tx_block && sw_ends_transaction(sql)) {
        nz_set_err(c, "the transaction of smartwire_transaction() ends only when the block "
                      "returns: COMMIT, ROLLBACK, END and ABORT are refused inside it; nothing was sent");
        return -1;
    }
    if (sql != SW_ISO_DATESTYLE && sw_sets_datestyle(sql)) {
        nz_set_err(c, "SET DATESTYLE is refused: the library reads DATE and TIMESTAMP text in "
                   "the ISO style only, and another DateStyle makes it decode dates wrongly "
                   "(#488); format a date in SQL with TO_CHAR; nothing was sent");
        return -1;
    }
    return 0;
}

/* (#153) Run sql under the re-entry guard, then give each kept notice to the
 * callback. The callbacks run only AFTER the answer was read to 'Z' (or the
 * connection was closed) and the transaction state is final, so a callback
 * sees the finished state and cannot interrupt the stream. Returns 0 or -1
 * with c->err set. */
static int sw_exec(smartwire_conn *c, const char *sql)
{
    c->busy = 1;
    int rc = sw_run(c, sql);
    if (c->notice_fn)
        for (int i = 0; i < c->nnotices && c->fd >= 0; i++)   /* stop after a close */
            c->notice_fn(c->notice_arg, c->notices[(c->notice_start + i) % SW_MAX_NOTICES]);
    c->busy = 0;
    return rc;
}

/* The result a caller gets when the SQL ran but produced no statement result
 * (comment-only SQL): an empty result, as before #153. */
static smartwire_result *sw_take(smartwire_conn *c, int i)
{
    smartwire_result *r = c->results[i];
    c->results[i] = NULL;
    c->update_count = r->update_count;
    return r;
}

/* (#635) The row count of one smartwire_query() call: the TOTAL of its INSERT,
 * UPDATE and DELETE statements (owner rule, as the Go driver). A text with
 * none of them keeps the last non-negative count of any statement, as before
 * ("CREATE TABLE ...; SELECT ..." has none). Before, the count was only the
 * last one, so "INSERT 3 rows; UPDATE 2 rows; SELECT 1" gave 2. */
static long long sw_call_count(const smartwire_conn *c)
{
    long long dml = 0, last = -1;
    int saw_dml = 0;
    for (int i = 0; i < c->nresults; i++) {
        const smartwire_result *r = c->results[i];
        if (r->update_count < 0) continue;
        last = r->update_count;
        if (r->tag && (strncmp(r->tag, "INSERT", 6) == 0 ||
                       strncmp(r->tag, "UPDATE", 6) == 0 ||
                       strncmp(r->tag, "DELETE", 6) == 0)) {
            dml += r->update_count; saw_dml = 1;
        }
    }
    return saw_dml ? dml : last;
}

/* (#153 review) The rule of smartwire_query() for a multi-statement string,
 * chosen so that no old caller loses rows or a count in silence. It is what
 * the library did before #153 whenever that worked (measured live):
 *   - the result is the LAST statement result that has a row descriptor
 *     (a SELECT, also with 0 rows); with none, the last result;
 *   - smartwire_update_count() is the total of the INSERT, UPDATE and DELETE
 *     counts (#635), or with none of them the last non-negative count
 *     ("INSERT ...; SELECT ..." gives the INSERT count). */
static smartwire_result *sw_pick_for_query(smartwire_conn *c)
{
    long long count = sw_call_count(c);
    int pick = c->nresults - 1;
    for (int i = c->nresults - 1; i >= 0; i--)
        if (c->results[i]->ncols > 0) { pick = i; break; }
    smartwire_result *r = sw_take(c, pick);
    c->update_count = count;
    return r;
}

smartwire_result *smartwire_query(smartwire_conn *c, const char *sql)
{
    if (!c) return NULL;
    int brc = sw_begin_call(c, sql);
    if (brc == -2) return NULL;                         /* re-entrant: refused */
    if (brc) return NULL;
    smartwire_result *r = NULL;
    if (sw_exec(c, sql)) {
        /* as before #153: the count of the statements before the error */
        long long count = sw_call_count(c);
        results_clear(c);
        c->update_count = count;
    } else if (c->nresults == 0) {
        r = result_new();
        if (!r) nz_set_err(c, "out of memory");
    } else {
        r = sw_pick_for_query(c);
        results_clear(c);
    }
    return r;
}

smartwire_result *smartwire_query_multi(smartwire_conn *c, const char *sql)
{
    if (!c) return NULL;
    int brc = sw_begin_call(c, sql);
    if (brc) return NULL;                               /* re-entrant or NULL sql */
    smartwire_result *r = NULL;
    int rc = sw_exec(c, sql);
    if (rc && c->nresults == 0) {
        c->update_count = -1;
    } else {
        if (rc) {
            /* Statement k failed: hand out 1..k-1 first, then the error. */
            snprintf(c->deferred_err, sizeof c->deferred_err, "%s", c->err);
            c->has_deferred_err = 1;
            c->err[0] = 0;
        }
        if (c->nresults == 0) {
            r = result_new();
            if (!r) nz_set_err(c, "out of memory");
        } else {
            c->result_pos = 1;
            r = sw_take(c, 0);
        }
    }
    return r;
}

smartwire_result *smartwire_next_result(smartwire_conn *c)
{
    if (!c || c->busy) return NULL;                     /* re-entrant: refused */
    if (c->stream) { nz_set_err(c, "%s", SW_STREAM_BUSY); return NULL; }   /* (#816) */
    if (c->result_pos < c->nresults) {
        smartwire_result *r = sw_take(c, c->result_pos);
        c->result_pos++;
        return r;
    }
    c->update_count = -1;
    if (c->has_deferred_err) {
        nz_set_err(c, "%s", c->deferred_err);
        c->has_deferred_err = 0;
        c->deferred_err[0] = 0;
    }
    return NULL;
}

/* ---- transactions (#981) ----------------------------------------------------
 *
 * The helpers run BEGIN, COMMIT and ROLLBACK through the same path as
 * smartwire_query(), so the rules of #153, #251 and #282 apply unchanged:
 * COMMIT of a FAILED transaction becomes ROLLBACK plus 40000, a COMMIT that
 * the server rolls back is 40000, and a broken answer is 08007.
 */
static int sw_tx_call(smartwire_conn *c, const char *sql)
{
    if (!c) return -1;
    int brc = sw_begin_call(c, sql);
    if (brc) return -1;                 /* re-entrant (-2) or a stream is open */
    /* NPS answers a second BEGIN with a notice only, and a COMMIT with no
     * transaction with a success tag. Neither may read as what the caller
     * asked for, so refuse them here and send nothing. */
    if (strcmp(sql, "BEGIN") == 0 && (c->in_tx || c->tx_failed)) {
        nz_set_err(c, "a transaction is already open (status %s): BEGIN was not sent "
                      "(SQLSTATE 25001)", c->tx_failed ? "FAILED" : "ACTIVE");
        return -1;
    }
    if (strcmp(sql, "COMMIT") == 0 && !c->in_tx && !c->tx_failed) {
        nz_set_err(c, "no transaction is open: COMMIT was not sent (SQLSTATE 25P01)");
        return -1;
    }
    int rc = sw_exec(c, sql);
    results_clear(c);
    return rc ? -1 : 0;
}

int smartwire_begin(smartwire_conn *c) { return sw_tx_call(c, "BEGIN"); }
int smartwire_commit(smartwire_conn *c) { return sw_tx_call(c, "COMMIT"); }
int smartwire_rollback(smartwire_conn *c) { return sw_tx_call(c, "ROLLBACK"); }

/* (CATALOG-AND-LOAD.md section 6) A transaction block. BEGIN, run fn, then
 * COMMIT when fn returned 0 and the transaction is not failed; else ROLLBACK.
 * BEGIN refuses an open transaction with 25001, so the block cannot nest and
 * cannot start inside a transaction of the caller (NPS has no savepoints).
 * While fn runs, in_tx_block makes sw_begin_call() refuse every statement that
 * ends the transaction, so the commit that the block reports is its own. */
int smartwire_transaction(smartwire_conn *c, smartwire_tx_fn fn, void *arg)
{
    if (!c) return -1;
    if (!fn) { nz_set_err(c, "smartwire_transaction: the block function is NULL; nothing was sent"); return -1; }
    if (c->in_tx_block) {
        nz_set_err(c, "smartwire_transaction: nested block refused (SQLSTATE 25001); nothing was sent");
        return -1;
    }
    if (smartwire_begin(c)) return -1;
    c->in_tx_block = 1;
    int frc = fn(c, arg);
    c->in_tx_block = 0;
    /* A stream that fn left open would make COMMIT and ROLLBACK fail with
     * SW_STREAM_BUSY and leave the server transaction open. Close it first
     * (this reads and drops the rest of its rows). A failed drain fails the
     * block, so the transaction is rolled back. */
    int stream_failed = 0;
    if (c->stream) {
        if (smartwire_stream_close(c->stream) != 0) stream_failed = 1;
        c->stream = NULL;   /* no-op when the close cleared it; guards a failed drain */
    }
    if (frc == 0 && stream_failed) {
        const char *why = "smartwire_transaction: a stream left open by the block failed while it was closed, "
                          "the transaction is rolled back";
        int had = smartwire_rollback(c);
        nz_set_err(c, "%s%s", why, had ? "; the ROLLBACK also failed" : "");
        return -1;
    }
    if (frc != 0) {
        char why[256];
        snprintf(why, sizeof why, "smartwire_transaction: the block returned %d, the transaction is rolled back", frc);
        if (smartwire_rollback(c)) {
            /* The block failed first; say that, and say that ROLLBACK failed too. */
            fprintf(stderr, "smartwire WARNING: ROLLBACK after a failed transaction block failed: %s\n",
                    smartwire_error(c));
            nz_set_err(c, "%s; the ROLLBACK also failed", why);
        } else nz_set_err(c, "%s", why);
        return -1;
    }
    if (c->tx_failed) {
        /* The block caught a statement error and went on. NPS rolls such a
         * transaction back; a COMMIT of it would read as success. */
        int had = smartwire_rollback(c);
        nz_set_err(c, "smartwire_transaction: a statement of the block failed, the transaction is "
                      "rolled back, not committed (SQLSTATE 40000)%s", had ? "; the ROLLBACK also failed" : "");
        return -1;
    }
    return smartwire_commit(c);
}

/* (section 6) CALL name(?, ...) with bound values. The name goes into the SQL
 * text, so it must be a name and nothing more: NAME or SCHEMA.NAME, each part
 * a plain name or a double-quoted name ("" is one quote, no NUL). */
static const char *sw_proc_part(const char *s)
{
    if (*s == '"') {
        const char *p = s + 1;
        int len = 0;
        for (;;) {
            if (!*p) return NULL;
            if (*p == '"') { if (p[1] == '"') { p += 2; len++; continue; } break; }
            p++; len++;
        }
        return len ? p + 1 : NULL;
    }
    if (!(isalpha((unsigned char)*s) || *s == '_')) return NULL;
    while (isalnum((unsigned char)*s) || *s == '_' || *s == '$') s++;
    return s;
}

smartwire_result *smartwire_callproc(smartwire_conn *c, const char *name, int nparams,
                                     const char *const *params)
{
    if (!c) return NULL;
    const char *e = name ? sw_proc_part(name) : NULL;
    if (e && *e == '.') e = sw_proc_part(e + 1);
    if (!e || *e || nparams < 0 || (nparams > 0 && !params)) {
        nz_set_err(c, "smartwire_callproc: %s; nothing was sent",
                   (!e || *e) ? "the procedure name is not NAME or SCHEMA.NAME (a quoted part may hold "
                                "any character except NUL)"
                              : "the parameter count or the parameter array is wrong");
        return NULL;
    }
    size_t cap = strlen(name) + 8 + (size_t)nparams * 3 + 2;
    char *sql = malloc(cap);
    if (!sql) { nz_set_err(c, "out of memory"); return NULL; }
    int k = snprintf(sql, cap, "CALL %s(", name);
    for (int i = 0; i < nparams; i++) { if (i) sql[k++] = ','; sql[k++] = '?'; }
    sql[k++] = ')'; sql[k] = 0;
    smartwire_result *r = smartwire_query_params(c, sql, nparams, params);
    free(sql);
    return r;
}

/* ---- streams (#816) -------------------------------------------------------
 *
 * smartwire_query() reads the whole answer before it returns, so the memory
 * grows with the row count (1M one-column rows: 343 MB). A stream reads one
 * row from the socket for each smartwire_stream_next() call, so the memory
 * stays flat. The reader is the same code as for smartwire_query()
 * (sw_read_answer() in stream mode), so every protocol rule stays the same.
 */
#define SW_STREAM_CLOSED "the connection was closed before the end of the stream: " \
                         "the rest of the rows was read and dropped"

struct smartwire_stream {
    smartwire_conn *c;         /* NULL after smartwire_close() drained it */
    sw_qstate q;               /* the deadlines of the stream's statement */
    sw_rd rd;
    char *sql;                 /* owned copy: the reader needs it to the end */
    int in_tx_before;
    int done;                  /* the answer was read to its end, or failed */
    int rc;                    /* 0, or -1: the stream failed */
    char err[256];             /* (#816) why the stream failed when c is gone */
    long long caller_since;    /* when control went back to the caller; 0 = never */
};


static void sw_stream_finish(smartwire_stream *s, int rc)
{
    smartwire_conn *c = s->c;
    s->done = 1;
    s->rc = sw_stmt_end(c, &s->q, 1, s->in_tx_before, rc);
    if (s->rc == 0) c->update_count = sw_call_count(c);
    c->stream = NULL;
    /* The notice callbacks run after the read to 'Z', as in sw_exec(). */
    c->busy = 1;
    if (c->notice_fn)
        for (int i = 0; i < c->nnotices && c->fd >= 0; i++)
            c->notice_fn(c->notice_arg, c->notices[(c->notice_start + i) % SW_MAX_NOTICES]);
    c->busy = 0;
}

/* Read on to the next row (1), the end (0) or a failure (-1). */
static int sw_stream_pump(smartwire_stream *s)
{
    smartwire_conn *c = s->c;
    /* The query timeout counts only the time the library waits for the
     * server. The time the caller held a row is not the server's: move the
     * deadline on by it, so a slow consumer never loses rows to a timeout
     * while the server has already sent them. */
    if (s->caller_since && s->q.timeout_at && !s->q.drain_at)
        s->q.timeout_at += sw_now_ms() - s->caller_since;
    /* (#1065) The same for the read-time bound of a held cancel. */
    if (s->caller_since && s->q.late_since) s->q.late_since += sw_now_ms() - s->caller_since;
    s->caller_since = 0;
    c->q = &s->q;
    int r = sw_read_answer(c, &s->rd);
    c->q = NULL;
    if (r == 1) { s->caller_since = sw_now_ms(); return 1; }
    sw_stream_finish(s, r);
    return s->rc;
}

/* Read the rest of the answer and drop it. Returns 0 (the connection is in
 * step), 1 (in step, but the server reported an error: smartwire_error()),
 * or -1 (the drain failed and the connection is closed). */
static int sw_stream_drain(smartwire_stream *s)
{
    smartwire_conn *c = s->c;
    s->rd.discard = 1;
    if (s->caller_since && s->q.timeout_at && !s->q.drain_at)     /* as sw_stream_pump() */
        s->q.timeout_at += sw_now_ms() - s->caller_since;
    if (s->caller_since && s->q.late_since) s->q.late_since += sw_now_ms() - s->caller_since;
    s->caller_since = 0;
    /* (#816, owner decision) An early close NEVER sends a cancel, in or
     * out of a transaction: it reads the rest of the answer and drops it.
     * Only smartwire_cancel() and the query timeout cancel a statement. A
     * server that sends nothing for c->drain_timeout_ms fails the read; the
     * connection is then given up as after any broken read (#264). */
    s->q.idle_ms = c->drain_timeout_ms;
    c->q = &s->q;
    int r = sw_read_answer(c, &s->rd);
    c->q = NULL;
    sw_stream_finish(s, r);
    if (c->closed) return -1;
    if (s->rc == 0) return 0;
    return 1;
}

smartwire_stream *smartwire_stream_open(smartwire_conn *c, const char *sql)
{
    if (!c) return NULL;
    if (sw_begin_call(c, sql)) return NULL;     /* re-entrant, stream open, NULL sql */
    smartwire_stream *s = calloc(1, sizeof *s);
    if (!s || !(s->sql = strdup(sql))) {
        free(s);
        nz_set_err(c, "out of memory");
        return NULL;
    }
    s->c = c;
    s->rd.sql = s->sql;
    s->rd.stream = 1;
    s->in_tx_before = c->in_tx;
    sw_stmt_begin(c, &s->q, 0);
    c->q = &s->q;
    int rc = sw_send_query(c, s->sql, 0);
    c->q = NULL;
    if (rc) {
        (void)sw_stmt_end(c, &s->q, 1, s->in_tx_before, -1);
        free(s->sql); free(s);
        return NULL;
    }
    c->stream = s;
    s->rd.late_first = c->late_possible;    /* (#1065) */
    c->late_possible = 0;
    /* Read to the row descriptor (1), or to the end of an answer with no
     * rows (0). A failure before the first row returns NULL: the reader has
     * read the answer to its end, or closed a broken connection. */
    if (sw_stream_pump(s) < 0) {
        smartwire_result_free(s->rd.sres);
        free(s->sql); free(s);
        return NULL;
    }
    return s;
}

int smartwire_stream_next(smartwire_stream *s)
{
    if (!s) return -1;
    if (s->rd.sres) result_clear_rows(s->rd.sres);  /* the last row is no longer valid */
    if (s->done || !s->c) return s->rc ? -1 : 0;
    if (s->c->busy) return -1;                        /* from a notice callback */
    return sw_stream_pump(s);
}

const char *smartwire_stream_error(const smartwire_stream *s)
{
    if (!s) return "stream is NULL";
    if (s->err[0]) return s->err;
    return s->c ? smartwire_error(s->c) : "";
}

const smartwire_result *smartwire_stream_result(const smartwire_stream *s)
{
    return s ? s->rd.sres : NULL;
}

int smartwire_stream_close(smartwire_stream *s)
{
    if (!s) return 0;
    int rc = 0;
    if (s->c && !s->done && !s->c->busy) rc = sw_stream_drain(s);
    else if (!s->c) rc = s->rc;                       /* smartwire_close() drained it */
    smartwire_result_free(s->rd.sres);
    free(s->sql);
    free(s);
    return rc;
}

/* ---- injection-safe parameter interpolation -----------------------------------
 *
 * On NUL bytes in parameters (GH #4): every other smartwire port rejects an
 * embedded NUL here, because the simple-query message is the SQL text plus a
 * trailing NUL and a NUL inside a parameter truncates the statement on the
 * wire. This API cannot make that check and does not pretend to: params are
 * NUL-TERMINATED char*, so an embedded NUL is not representable in the input
 * — a value containing one has already been cut short before we are called,
 * and no inspection of a char* can recover the fact. The guard therefore
 * belongs in every length-aware caller that binds over this API; the PHP
 * binding in this programme does exactly that (see SmartWire::queryParams),
 * as it is the last layer that still knows the true byte length.
 *
 * A length-aware C entry point (smartwire_query_params_n taking sizes) would
 * let the check live here; it is not added speculatively, but that is the
 * shape it would take.
 */

/* GH #80: the placeholder scanner must agree with the server lexer about
 * what is "outside" SQL text. It skips -- line comments, slash-star
 * block comments, "double-quoted" identifiers ("" escape) and 'string'
 * literals ('' escape). A '?' counts as a placeholder only outside all of
 * them. An unterminated literal, identifier or block comment fails the
 * render: guessing the server's view there is how a bound value becomes SQL.
 *
 * (#981) The scan is separate from the render, so smartwire_prepare() scans
 * a template ONCE and each execute only joins the parts. It also records the
 * ';' statement separators outside literals and comments: a batch must be
 * one statement. */
typedef struct {
    size_t *pos;               /* byte offset of each '?' */
    int n, cap;
    int nsemi;                 /* ';' outside literals and comments */
    size_t last_semi;          /* offset of the last such ';' */
} sw_scan;

static void sw_scan_free(sw_scan *sc) { free(sc->pos); memset(sc, 0, sizeof *sc); }

/* Returns 0, or -1 with c->err set. */
static int sw_scan_sql(smartwire_conn *c, const char *sql, sw_scan *sc)
{
    memset(sc, 0, sizeof *sc);
    const char *s = sql;
    while (*s) {
        if (*s == '\'' || *s == '"') {
            char qc = *s++;
            for (;;) {
                if (!*s) {
                    nz_set_err(c, "unterminated %s in SQL text",
                               qc == '\'' ? "string literal" : "quoted identifier");
                    sw_scan_free(sc);
                    return -1;
                }
                if (*s == qc) {
                    s++;
                    if (*s == qc) { s++; continue; }   /* doubled = escape */
                    break;
                }
                s++;
            }
        } else if (s[0] == '-' && s[1] == '-') {
            while (*s && *s != '\n' && *s != '\r') s++;     /* CR or LF ends it */
        } else if (s[0] == '/' && s[1] == '*') {
            const char *e = sw_block_comment_end(s);
            if (!e) { nz_set_err(c, "unterminated block comment in SQL text"); sw_scan_free(sc); return -1; }
            s = e;
        } else if (*s == '?') {
            if (sc->n == sc->cap) {
                int cap = sc->cap ? sc->cap * 2 : 8;
                size_t *np = realloc(sc->pos, sizeof *np * (size_t)cap);
                if (!np) { nz_set_err(c, "out of memory"); sw_scan_free(sc); return -1; }
                sc->pos = np; sc->cap = cap;
            }
            sc->pos[sc->n++] = (size_t)(s - sql);
            s++;
        } else {
            if (*s == ';') { sc->nsemi++; sc->last_semi = (size_t)(s - sql); }
            s++;
        }
    }
    return 0;
}

/* Quote one value: single quotes, every embedded quote doubled -- the
 * complete injection defence on NPS (backslash is literal). NULL is SQL
 * NULL. Returns 0 or -1 (no memory). */
static int sw_put_param(nz_buf *out, const char *v)
{
    if (!v) return buf_puts(out, "NULL");
    if (buf_putc(out, '\'')) return -1;
    for (const char *q = v; *q; q++) {
        if (*q == '\'' && buf_putc(out, '\'')) return -1;
        if (buf_putc(out, *q)) return -1;
    }
    return buf_putc(out, '\'');
}

/* Join the first len bytes of the scanned text with the values. Returns 0,
 * or -1 with c->err set. A failed append never sends a cut statement. */
static int sw_join_params(smartwire_conn *c, const char *sql, size_t len, const sw_scan *sc,
                          int nparams, const char *const *params, nz_buf *out)
{
    if (sc->n > nparams) {
        nz_set_err(c, "parameter %d not supplied", nparams + 1);
        return -1;
    }
    if (sc->n != nparams) {
        nz_set_err(c, "%d parameters supplied but %d placeholders", nparams, sc->n);
        return -1;
    }
    size_t at = 0;
    for (int i = 0; i < sc->n && sc->pos[i] < len; i++) {
        if (buf_put(out, sql + at, sc->pos[i] - at) || sw_put_param(out, params[i])) {
            nz_set_err(c, "out of memory");
            return -1;
        }
        at = sc->pos[i] + 1;
    }
    if (buf_put(out, sql + at, len - at)) { nz_set_err(c, "out of memory"); return -1; }
    return 0;
}

/* On success *out holds the rendered text (caller frees out->p). */
static int sw_render_params(smartwire_conn *c, const char *sql, int nparams,
                            const char *const *params, nz_buf *out)
{
    sw_scan sc;
    if (sw_scan_sql(c, sql, &sc)) return -1;
    int rc = sw_join_params(c, sql, strlen(sql), &sc, nparams, params, out);
    sw_scan_free(&sc);
    return rc;
}

smartwire_result *smartwire_query_params(smartwire_conn *c, const char *sql,
                           int nparams, const char *const *params)
{
    nz_buf out = {0};
    if (!c) return NULL;
    /* (#153 review) clear the state of the last call BEFORE any refusal */
    if (sw_begin_call(c, sql)) return NULL;
    if (nparams > 0 && !params) {
        nz_set_err(c, "parameter array is NULL but %d parameters were declared", nparams);
        return NULL;
    }
    if (sw_render_params(c, sql, nparams, params, &out) != 0) {
        free(out.p);
        return NULL;
    }
    smartwire_result *r = smartwire_query(c, out.p ? out.p : sql);
    free(out.p);
    return r;
}

/* (#981) smartwire_stream_open() with bound parameters. */
smartwire_stream *smartwire_stream_open_params(smartwire_conn *c, const char *sql,
                           int nparams, const char *const *params)
{
    nz_buf out = {0};
    if (!c) return NULL;
    if (sw_begin_call(c, sql)) return NULL;       /* the state of the last call goes first */
    if (nparams > 0 && !params) {
        nz_set_err(c, "parameter array is NULL but %d parameters were declared", nparams);
        return NULL;
    }
    if (sw_render_params(c, sql, nparams, params, &out) != 0) {
        free(out.p);
        return NULL;
    }
    smartwire_stream *s = smartwire_stream_open(c, out.p ? out.p : sql);
    free(out.p);
    return s;
}

/* ---- prepared statements and batches (#981) -----------------------------------
 *
 * NPS has no server-side prepare on the simple-query protocol, so a
 * statement is the checked template and the offsets of its placeholders.
 * It holds no connection: the caller passes one to each execute.
 */
struct smartwire_stmt {
    char *sql;                 /* owned copy of the checked text */
    sw_scan sc;                /* the '?' offsets and the ';' separators */
    /* 1 = ONE INSERT, UPDATE or DELETE: a batch may join its sets. body_len
     * is the length of the text without a final ';' and the blanks after
     * it, so that the sets join with a separator of the library. */
    int batchable;
    size_t body_len;
};

smartwire_stmt *smartwire_prepare(smartwire_conn *c, const char *sql)
{
    if (!c) return NULL;
    /* (#1033 review) prepare sends nothing, so it must not clear the state
     * of the last call: sw_begin_call() would drop the unread results of a
     * smartwire_query_multi(), its notices and its update count. Check only
     * what makes the connection unusable now. */
    if (c->busy) return NULL;
    if (c->stream) { nz_set_err(c, "%s", SW_STREAM_BUSY); return NULL; }
    if (!sql) { nz_set_err(c, "SQL text is NULL: nothing to prepare"); return NULL; }
    if (sw_blank(sql)) {
        nz_set_err(c, "empty SQL statement: nothing to prepare");
        return NULL;
    }
    smartwire_stmt *st = calloc(1, sizeof *st);
    if (!st || !(st->sql = strdup(sql))) {
        free(st);
        nz_set_err(c, "out of memory");
        return NULL;
    }
    if (sw_scan_sql(c, st->sql, &st->sc)) {
        free(st->sql); free(st);
        return NULL;
    }
    st->body_len = strlen(st->sql);
    /* One statement: no ';' outside literals and comments, or one final
     * ';' with only blanks after it. Text after a ';' is a second
     * statement, and its result would shift the set numbers of a batch. */
    int one = st->sc.nsemi == 0 ||
              (st->sc.nsemi == 1 && sw_blank(st->sql + st->sc.last_semi + 1));
    if (one && st->sc.nsemi == 1) st->body_len = st->sc.last_semi;
    st->batchable = one && (sw_first_keyword_is(sql, "INSERT") ||
                            sw_first_keyword_is(sql, "UPDATE") ||
                            sw_first_keyword_is(sql, "DELETE"));
    return st;
}

int smartwire_stmt_nparams(const smartwire_stmt *st) { return st ? st->sc.n : -1; }

void smartwire_stmt_free(smartwire_stmt *st)
{
    if (!st) return;
    sw_scan_free(&st->sc);
    free(st->sql);
    free(st);
}

/* The checks of every statement call, after sw_begin_call(). */
static int sw_stmt_args(smartwire_conn *c, const smartwire_stmt *st, int nparams,
                        const char *const *params)
{
    if (!st) { nz_set_err(c, "statement is NULL: nothing was sent"); return -1; }
    if (nparams > 0 && !params) {
        nz_set_err(c, "parameter array is NULL but %d parameters were declared", nparams);
        return -1;
    }
    return 0;
}

smartwire_result *smartwire_stmt_execute(smartwire_conn *c, const smartwire_stmt *st,
                           int nparams, const char *const *params)
{
    if (!c) return NULL;
    if (sw_begin_call(c, st ? st->sql : "")) return NULL;
    if (sw_stmt_args(c, st, nparams, params)) return NULL;
    nz_buf out = {0};
    if (sw_join_params(c, st->sql, strlen(st->sql), &st->sc, nparams, params, &out)) {
        free(out.p);
        return NULL;
    }
    smartwire_result *r = smartwire_query(c, out.p);
    free(out.p);
    return r;
}

smartwire_stream *smartwire_stmt_stream(smartwire_conn *c, const smartwire_stmt *st,
                           int nparams, const char *const *params)
{
    if (!c) return NULL;
    if (sw_begin_call(c, st ? st->sql : "")) return NULL;
    if (sw_stmt_args(c, st, nparams, params)) return NULL;
    nz_buf out = {0};
    if (sw_join_params(c, st->sql, strlen(st->sql), &st->sc, nparams, params, &out)) {
        free(out.p);
        return NULL;
    }
    smartwire_stream *s = smartwire_stream_open(c, out.p);
    free(out.p);
    return s;
}

/* (#981) The limits of one batch message: one round trip carries at most
 * this many sets and this much SQL text. A single set that is longer goes
 * alone. */
#define SW_BATCH_MAX_SETS  1000
#define SW_BATCH_MAX_BYTES (64 * 1024)

/* Fail a batch: every count is -1, *failed_set is k, and the error starts
 * with what happened to the sets. why is the error of the failure. */
static int sw_batch_fail(smartwire_conn *c, int k, int nsets, const char *state,
                         const char *why, long long *counts, int *failed_set)
{
    char w[512];
    snprintf(w, sizeof w, "%s", why);
    if (k > 0)
        nz_set_err(c, "batch: parameter set %d of %d failed (%s): %s", k, nsets, state, w);
    else
        nz_set_err(c, "batch: %s: %s", state, w);
    if (counts) for (int i = 0; i < nsets; i++) counts[i] = -1;
    if (failed_set) *failed_set = k;
    return -1;
}

/* (#1033 review) A refusal before the send: the header promises that
 * every counts[i] is -1 after a -1 return. Without this, a caller that
 * reads counts[] after a refusal saw the counts of an older batch. */
static int sw_batch_refuse(int nsets, long long *counts)
{
    if (counts) for (int i = 0; i < nsets; i++) counts[i] = -1;
    return -1;
}

int smartwire_execute_batch(smartwire_conn *c, const smartwire_stmt *st, int nsets,
                           const char *const *params, long long *counts, int *failed_set)
{
    if (failed_set) *failed_set = 0;
    if (!c) return sw_batch_refuse(nsets, counts);
    if (sw_begin_call(c, st ? st->sql : "")) return sw_batch_refuse(nsets, counts);
    if (nsets < 0) { nz_set_err(c, "batch: %d parameter sets: nothing was sent", nsets); return -1; }
    int np = st ? st->sc.n : 0;
    if (sw_stmt_args(c, st, nsets > 0 ? np : 0, params)) return sw_batch_refuse(nsets, counts);
    if (!st->batchable) {
        nz_set_err(c, "batch: the statement must be ONE INSERT, UPDATE or DELETE: "
                      "nothing was sent");
        return sw_batch_refuse(nsets, counts);
    }
    if (nsets == 0) return 0;
    /* (#153) A FAILED transaction refuses every statement but ROLLBACK. */
    if (c->tx_failed) {
        nz_set_err(c, "batch: %s; nothing was sent", SW_ABORTED_MSG);
        return sw_batch_refuse(nsets, counts);
    }

    /* No transaction open: run all sets in one, so a failure rolls back
     * every set (all or nothing, as the Python driver, #835). */
    int own_tx = !c->in_tx;
    if (own_tx) {
        int rc = sw_exec(c, "BEGIN");
        results_clear(c);
        if (rc) return sw_batch_fail(c, 0, nsets, "the BEGIN of the batch failed, no set was sent",
                                     c->err, counts, failed_set);
    }
    nz_buf msg = {0};
    int done = 0;
    long long total = 0;
    while (done < nsets) {
        /* Join the sets of one message. Each set ends with "\n;": the line
         * break ends a "--" comment of the template, so the ';' always
         * separates the statements. */
        msg.len = 0;
        int k = done;
        while (k < nsets && k - done < SW_BATCH_MAX_SETS) {
            size_t before = msg.len;
            if (sw_join_params(c, st->sql, st->body_len, &st->sc, np,
                               np ? params + (size_t)k * (size_t)np : NULL, &msg) ||
                buf_puts(&msg, "\n;")) {
                if (!c->err[0]) nz_set_err(c, "out of memory");
                char why[512];
                snprintf(why, sizeof why, "%s", c->err);
                free(msg.p);
                if (own_tx && !c->closed) { (void)sw_exec(c, "ROLLBACK"); results_clear(c); }
                return sw_batch_fail(c, k + 1, nsets, own_tx ? "it was not sent; the batch "
                                     "transaction is rolled back, no set is committed"
                                     : "it was not sent; the sets before it ran in the open "
                                     "transaction", why, counts, failed_set);
            }
            if (msg.len > SW_BATCH_MAX_BYTES && k > done) {   /* the last set goes next time */
                msg.len = before;
                msg.p[before] = 0;
                break;
            }
            k++;
        }
        int rc = sw_exec(c, msg.p);
        /* Each set that ran gives one result, in order. A set that failed
         * gives none, and the server runs nothing after it. */
        int ran = c->nresults;
        for (int i = 0; i < ran && done + i < nsets; i++) {
            long long n = c->results[i]->update_count;
            if (counts) counts[done + i] = n;
            if (n > 0) total += n;
        }
        results_clear(c);
        if (rc) {
            int bad = done + ran + 1;
            char why[512];
            snprintf(why, sizeof why, "%s", c->err);
            free(msg.p);
            const char *state;
            if (own_tx && c->closed)
                state = "the connection is closed; the server rolls back the transaction "
                        "of a closed session, so no set is committed";
            else if (own_tx) {
                int rbrc = sw_exec(c, "ROLLBACK");
                results_clear(c);
                state = rbrc ? "the ROLLBACK of the batch transaction failed, so the "
                               "connection is closed and the server rolls the sets back"
                             : "all sets are rolled back: the batch ran in one transaction, "
                               "none is committed";
            } else if (c->closed)
                state = "the connection is closed; the server rolls back the open transaction";
            else if (c->tx_failed)
                state = "the open transaction is failed: roll it back";
            else
                state = "the sets before it ran in the open transaction, which is still open";
            return sw_batch_fail(c, bad, nsets, state, why, counts, failed_set);
        }
        if (ran != k - done) {
            /* (#1033 review) No error, but not one result per set: the
             * server ran an unknown part of the message. The counts would
             * be stale and the total wrong, so this is a protocol error,
             * never a success. Only the transaction of the batch itself is
             * rolled back; the caller owns an open transaction. */
            char why[512];
            snprintf(why, sizeof why, "the server answered %d of %d parameter sets of a "
                     "message with no error (SQLSTATE 08P01)", ran, k - done);
            free(msg.p);
            const char *state;
            if (own_tx && !c->closed) {
                int rbrc = sw_exec(c, "ROLLBACK");
                results_clear(c);
                state = rbrc ? "protocol error; the ROLLBACK of the batch transaction failed"
                             : "protocol error; all sets are rolled back, none is committed";
            } else if (own_tx)
                state = "protocol error; the connection is closed, no set is committed";
            else
                state = "protocol error; the open transaction holds an unknown part of the "
                        "batch: roll it back";
            return sw_batch_fail(c, 0, nsets, state, why, counts, failed_set);
        }
        done = k;
    }
    free(msg.p);
    if (own_tx) {
        int rc = sw_exec(c, "COMMIT");
        results_clear(c);
        if (rc) return sw_batch_fail(c, 0, nsets, "the COMMIT of the batch failed", c->err,
                                     counts, failed_set);
    }
    c->update_count = total;            /* the rows of all sets */
    return 0;
}

/* ---- Kerberos ------------------------------------------------------------------
 * Two wire flavours, both implemented, chosen by the code the server offers:
 *
 *   code 2  (AUTH_REQ_KRB5) — the legacy MIT krb5_sendauth() exchange that
 *           predates GSS-API. Three length-prefixed fields go out
 *           ("KRB5_SENDAUTH_V1.0\0", "netezza\0", bare AP-REQ) and a status
 *           word + bare AP-REP come back. THIS is the path smartwire actually
 *           takes on NPS 7.2, because it announces CLIENT_TYPE ODBC (2).
 *   code 7  (AUTH_REQ_GSS) — PostgreSQL-style GSS-API token exchange, tokens
 *           passed through verbatim in normal message framing.
 *
 * ★ THE TWO LENGTH CONVENTIONS. In the sendauth exchange each int32 length
 * counts ONLY the bytes that follow it. In every other message on this socket
 * (send_msg) the int32 length INCLUDES its own four bytes. Using send_msg for
 * the sendauth fields corrupts all three lengths and the server hangs waiting
 * for four bytes that never come — hence the separate krb_write_lp() below.
 * Do not "simplify" one into the other.
 */

/*
 * Minimal, ABI-compatible restatement of the GSSAPI types we call. We must NOT
 * #include <gssapi/gssapi.h>: that would turn krb5-devel into a BUILD
 * dependency of a driver whose shipped promise (and whose rpm/deb manifests)
 * declare no Kerberos dependency at all. These layouts are the GSSAPI v2 C
 * bindings (RFC 2744) as implemented by MIT krb5 and Heimdal and have not
 * changed in either since; the library itself is loaded at runtime.
 */
typedef uint32_t sw_om32;
typedef struct { size_t length; void *value; } sw_gbuf;
/* (#99) Apple's GSS.framework and Homebrew MIT krb5 headers build with
 * #pragma pack(2) on Intel macOS, which puts gss_OID_desc.elements at offset
 * 4. Match that layout, or gss_import_name reads a bad OID pointer. */
#if defined(__APPLE__) && defined(__x86_64__)
#pragma pack(push, 2)
#endif
typedef struct { sw_om32 length; void *elements; } sw_goid_desc;
#if defined(__APPLE__) && defined(__x86_64__)
#pragma pack(pop)
#endif
typedef sw_goid_desc *sw_goid;
typedef void *sw_gname;
typedef void *sw_gctx;

enum {
    SW_GSS_MUTUAL_FLAG = 2,          /* ap-options mutual-required, matching the
                                        real capture PROTOCOL.md documents */
    SW_GSS_CONTINUE_NEEDED = 1,      /* supplementary bit 0 of the major status */
    SW_GSS_ERROR_MASK = 0xFFFF0000u, /* routine + calling error fields */
    SW_GSS_CODE = 1, SW_MECH_CODE = 2 /* status_type for display_status */
};

/* DER-encoded OID bodies, spelled out so no GSSAPI *data* symbol has to be
 * dlsym'd (data exports are the least portable part of the GSSAPI ABI). */
static const unsigned char SW_OID_KRB5[]   = /* 1.2.840.113554.1.2.2 */
    { 0x2a,0x86,0x48,0x86,0xf7,0x12,0x01,0x02,0x02 };
static const unsigned char SW_OID_HOSTSVC[] = /* 1.2.840.113554.1.2.1.4 */
    { 0x2a,0x86,0x48,0x86,0xf7,0x12,0x01,0x02,0x01,0x04 };

typedef struct {
    void *lib;
    sw_om32 (*import_name)(sw_om32 *, sw_gbuf *, sw_goid, sw_gname *);
    sw_om32 (*init_sec_context)(sw_om32 *, void *, sw_gctx *, sw_gname, sw_goid,
                                sw_om32, sw_om32, void *, sw_gbuf *, sw_goid *,
                                sw_gbuf *, sw_om32 *, sw_om32 *);
    sw_om32 (*delete_sec_context)(sw_om32 *, sw_gctx *, sw_gbuf *);
    sw_om32 (*release_name)(sw_om32 *, sw_gname *);
    sw_om32 (*release_buffer)(sw_om32 *, sw_gbuf *);
    sw_om32 (*display_status)(sw_om32 *, sw_om32, int, sw_goid, sw_om32 *, sw_gbuf *);
} sw_gssapi;

/* Resolved once per process: dlopen/dlsym are not free and a connection pool
 * would otherwise pay for them on every single connect. */
static sw_gssapi GSSAPI;

typedef struct { sw_gctx ctx; sw_gname target; } krb_state;

/* (#99) GSSAPI library candidates, in load order. NULL-terminated. */
static const char *const krb_candidates[] = {
#if defined(__APPLE__)
    "/System/Library/Frameworks/GSS.framework/GSS",
    "/opt/homebrew/opt/krb5/lib/libgssapi_krb5.2.2.dylib",
    "/usr/local/opt/krb5/lib/libgssapi_krb5.2.2.dylib",
#else
    "/usr/lib64/libgssapi_krb5.so.2",                   /* RHEL family */
    "/usr/lib/x86_64-linux-gnu/libgssapi_krb5.so.2",    /* Debian family */
    "/usr/lib/aarch64-linux-gnu/libgssapi_krb5.so.2",
    "/usr/lib/libgssapi_krb5.so.2",
    /* Versioned soname next: it is what every distribution ships and it
     * survives a host that has the runtime but not the -devel symlink. */
    "libgssapi_krb5.so.2",
    "libgssapi_krb5.so",
    "libgssapi.so.3",                                   /* Heimdal */
#endif
    NULL
};

static int krb_load(smartwire_conn *c)
{
    if (GSSAPI.lib) return 0;
    /* (#99) On macOS dyld searches the current directory for a bare leaf
     * name, so a planted file there would load into this process. Only
     * absolute candidates are tried on macOS. glibc never searches the cwd,
     * so Linux keeps the sonames after the absolute distribution paths. */
    void *h = NULL;
    for (size_t i = 0; !h && krb_candidates[i]; i++)
        h = dlopen(krb_candidates[i], RTLD_LAZY);
    if (!h) {
        /* dlerror() CLEARS the error on read, so it must be called exactly
         * once — calling it twice (e.g. inside a ternary) always reported
         * "(null)" and threw away the real reason. */
        const char *why = dlerror();
        nz_set_err(c, "Kerberos requested but the system GSSAPI runtime could "
                      "not be loaded (%s) — install it (RHEL/CentOS: krb5-libs; "
                      "Debian/Ubuntu: libgssapi-krb5-2), or connect with a "
                      "password instead", why ? why : "dlopen failed");
        return -1;
    }
    sw_gssapi g = {0};
    g.lib = h;
    /* One cast site per symbol; a missing symbol means we loaded something
     * that is not a GSSAPI library, which must be a loud failure rather than a
     * NULL call later. */
    *(void **)&g.import_name        = dlsym(h, "gss_import_name");
    *(void **)&g.init_sec_context   = dlsym(h, "gss_init_sec_context");
    *(void **)&g.delete_sec_context = dlsym(h, "gss_delete_sec_context");
    *(void **)&g.release_name       = dlsym(h, "gss_release_name");
    *(void **)&g.release_buffer     = dlsym(h, "gss_release_buffer");
    *(void **)&g.display_status     = dlsym(h, "gss_display_status");
    if (!g.import_name || !g.init_sec_context || !g.delete_sec_context ||
        !g.release_name || !g.release_buffer || !g.display_status) {
        dlclose(h);
        nz_set_err(c, "loaded a GSSAPI library but it is missing the standard "
                      "gss_* entry points — check that libgssapi_krb5.so.2 on "
                      "this host is the MIT/Heimdal runtime");
        return -1;
    }
    GSSAPI = g;
    return 0;
}

/* Collect one GSSAPI status chain into a caller buffer (the mech-specific
 * chain carries the krb5 text an operator can actually act on). */
static void krb_status_text(sw_om32 code, int type, char *out, size_t outlen)
{
    sw_om32 ctxid = 0, minor = 0;
    size_t used = 0;
    out[0] = 0;
    do {
        sw_gbuf msg = {0, NULL};
        if (GSSAPI.display_status(&minor, code, type, NULL, &ctxid, &msg) & SW_GSS_ERROR_MASK)
            return;
        if (msg.value && used + msg.length + 2 < outlen) {
            if (used) { out[used++] = ';'; out[used++] = ' '; }
            memcpy(out + used, msg.value, msg.length);
            used += msg.length;
            out[used] = 0;
        }
        GSSAPI.release_buffer(&minor, &msg);
    } while (ctxid);
}

/*
 * Turn a GSSAPI failure into the message an operator needs. The single most
 * common cause by far is "no ticket / expired ticket", and the raw GSSAPI text
 * for it ("No Kerberos credentials available", "No credentials cache found")
 * tells a DBA nothing about what to do — so those two cases get an explicit
 * "run kinit" instruction. Everything else is reported verbatim, both status
 * chains, so nothing is ever swallowed.
 */
static int krb_fail(smartwire_conn *c, const char *what, sw_om32 maj, sw_om32 min)
{
    char gtext[256], mtext[256];
    krb_status_text(maj, SW_GSS_CODE, gtext, sizeof gtext);
    krb_status_text(min, SW_MECH_CODE, mtext, sizeof mtext);
    if (strstr(mtext, "credentials cache") || strstr(mtext, "No credentials") ||
        strstr(gtext, "No credentials") || strstr(mtext, "not found in cache"))
        nz_set_err(c, "no Kerberos ticket — run kinit and retry (%s: %s)", what, mtext);
    else if (strstr(mtext, "expired") || strstr(gtext, "expired"))
        nz_set_err(c, "Kerberos ticket expired — run kinit and retry (%s: %s)", what, mtext);
    else if (strstr(mtext, "Server not found"))
        nz_set_err(c, "Kerberos: SPN netezza/<host> is not in the KDC — the host "
                      "must be the appliance FQDN exactly as it appears in the "
                      "appliance's own keytab (%s: %s)", what, mtext);
    else if (strstr(mtext, "Clock skew"))
        nz_set_err(c, "Kerberos: clock skew between this host and the KDC is too "
                      "great (%s: %s)", what, mtext);
    else
        nz_set_err(c, "Kerberos %s failed: %s / %s", what, gtext, mtext);
    return -1;
}

/* Import the target name and take the first leg of the context. The SPN's
 * service component is the literal "netezza" — the same constant sent in
 * plaintext as the sendauth service name, and the sole entry in the
 * appliance's keytab. */
static int krb_begin(smartwire_conn *c, const char *host, krb_state *k)
{
    memset(k, 0, sizeof *k);
    if (krb_load(c)) return -1;
    char spn[512];
    snprintf(spn, sizeof spn, "netezza@%s", host);   /* GSS host-based-service form */
    sw_gbuf nb;
    nb.value = spn;
    nb.length = strlen(spn);
    sw_goid_desc hostsvc = { (sw_om32)sizeof SW_OID_HOSTSVC, (void *)SW_OID_HOSTSVC };
    sw_om32 maj, min;
    maj = GSSAPI.import_name(&min, &nb, &hostsvc, &k->target);
    if (maj & SW_GSS_ERROR_MASK) return krb_fail(c, "SPN import", maj, min);
    return 0;
}

/*
 * One init_sec_context leg. *out is malloc'd (caller frees) because the GSS
 * buffer must be released back to the library before we do any socket I/O —
 * holding library-owned memory across a blocking write is how leaks and
 * use-after-free creep into GSS code.
 */
static int krb_step(smartwire_conn *c, krb_state *k,
                    const unsigned char *in, size_t inlen,
                    unsigned char **out, size_t *outlen, int *complete,
                    sw_om32 *ret_flags)
{
    sw_gbuf inbuf = { inlen, (void *)in }, outbuf = {0, NULL};
    sw_om32 maj, min, flags = 0;
    sw_goid_desc krb5 = { (sw_om32)sizeof SW_OID_KRB5, (void *)SW_OID_KRB5 };
    *out = NULL; *outlen = 0;
    maj = GSSAPI.init_sec_context(&min, NULL, &k->ctx, k->target, &krb5,
                                  SW_GSS_MUTUAL_FLAG, 0, NULL,
                                  inlen ? &inbuf : NULL, NULL, &outbuf,
                                  &flags, NULL);
    if (maj & SW_GSS_ERROR_MASK) {
        sw_om32 ignore;
        if (outbuf.value) GSSAPI.release_buffer(&ignore, &outbuf);
        return krb_fail(c, "context initialisation", maj, min);
    }
    if (outbuf.length) {
        *out = malloc(outbuf.length);
        if (*out) { memcpy(*out, outbuf.value, outbuf.length); *outlen = outbuf.length; }
    }
    sw_om32 ignore;
    if (outbuf.value) GSSAPI.release_buffer(&ignore, &outbuf);
    if (outbuf.length && !*out) { nz_set_err(c, "out of memory"); return -1; }
    *complete = (maj & SW_GSS_CONTINUE_NEEDED) ? 0 : 1;
    if (ret_flags) *ret_flags = flags;     /* SW_GSS_MUTUAL_FLAG = server proved itself */
    return 0;
}

static void krb_end(krb_state *k)
{
    sw_om32 ignore;
    if (k->ctx) GSSAPI.delete_sec_context(&ignore, &k->ctx, NULL);
    if (k->target) GSSAPI.release_name(&ignore, &k->target);
}

/* ---- ASN.1 / GSS-token surgery for the legacy sendauth path ----------------
 * gss_init_sec_context() can only emit a GSS-API InitialContextToken:
 *     0x60 <BER len> 06 <oid len> <mech OID> <2-byte token id> <AP-REQ>
 * krb5_sendauth() wants the *bare* AP-REQ with no envelope at all. We parse
 * the BER lengths properly (definite short AND long form) instead of skipping
 * a fixed offset: a hardcoded "byte 18 onward" happens to be right for the
 * 9-byte krb5 mech OID with a 2-byte long-form length, and silently wrong the
 * moment either changes. The AP-REQ tag check at the end is the tripwire that
 * proves the parse landed where we think it did.
 */

/* Read one BER definite length, advancing *pos. Returns -1 on a truncated or
 * indefinite-form length (neither can appear in a valid GSS token). */
static long asn1_len(const unsigned char *b, size_t n, size_t *pos)
{
    if (*pos >= n) return -1;
    unsigned first = b[(*pos)++];
    if (!(first & 0x80)) return (long)first;
    unsigned cnt = first & 0x7F;
    if (cnt == 0 || cnt > 4 || *pos + cnt > n) return -1;
    long len = 0;
    while (cnt--) len = (len << 8) | b[(*pos)++];
    return len;
}

/* Point *ap at the bare AP-REQ inside a GSS InitialContextToken. */
static int krb_strip_gss(smartwire_conn *c, const unsigned char *tok, size_t n,
                         const unsigned char **ap, size_t *aplen)
{
    size_t p = 1;
    if (n < 2 || tok[0] != 0x60) {
        nz_set_err(c, "Kerberos: GSS token starts with 0x%02x, expected 0x60 "
                      "(InitialContextToken)", n ? tok[0] : 0);
        return -1;
    }
    if (asn1_len(tok, n, &p) < 0) { nz_set_err(c, "Kerberos: bad GSS token length"); return -1; }
    if (p >= n || tok[p] != 0x06) { nz_set_err(c, "Kerberos: GSS token has no mech OID"); return -1; }
    p++;
    long oidlen = asn1_len(tok, n, &p);
    if (oidlen < 0 || p + (size_t)oidlen + 2 > n) {
        nz_set_err(c, "Kerberos: truncated GSS token");
        return -1;
    }
    p += (size_t)oidlen + 2;          /* mech OID, then the 2-byte token id */
    if (tok[p] != 0x6e) {
        nz_set_err(c, "Kerberos: stripped token starts with 0x%02x, not the "
                      "AP-REQ tag 0x6e — the GSS wrapper parse is wrong", tok[p]);
        return -1;
    }
    *ap = tok + p;
    *aplen = n - p;
    return 0;
}

/* Re-wrap the server's bare AP-REP as a GSS token so init_sec_context() —
 * which only understands its own format — can complete mutual auth with it. */
static unsigned char *krb_wrap_gss(const unsigned char *ap, size_t n, size_t *outlen)
{
    static const unsigned char tokid[2] = { 0x02, 0x00 };  /* AP-REP, RFC 1964 */
    size_t inner = 2 + sizeof SW_OID_KRB5 + sizeof tokid + n;  /* 06 <len> OID id AP-REP */
    unsigned char lenb[5];
    size_t lenn;
    if (inner < 0x80) { lenb[0] = (unsigned char)inner; lenn = 1; }
    else if (inner <= 0xFF) { lenb[0] = 0x81; lenb[1] = (unsigned char)inner; lenn = 2; }
    else { lenb[0] = 0x82; lenb[1] = (unsigned char)(inner >> 8); lenb[2] = (unsigned char)inner; lenn = 3; }
    unsigned char *out = malloc(1 + lenn + inner);
    if (!out) return NULL;
    size_t p = 0;
    out[p++] = 0x60;
    memcpy(out + p, lenb, lenn); p += lenn;
    out[p++] = 0x06;
    out[p++] = (unsigned char)sizeof SW_OID_KRB5;
    memcpy(out + p, SW_OID_KRB5, sizeof SW_OID_KRB5); p += sizeof SW_OID_KRB5;
    memcpy(out + p, tokid, sizeof tokid); p += sizeof tokid;
    memcpy(out + p, ap, n); p += n;
    *outlen = p;
    return out;
}

/* [int32 len][payload] where len EXCLUDES itself — the sendauth convention.
 * See the section header: send_msg() would add 4 to every length here. */
static int krb_write_lp(smartwire_conn *c, const void *payload, size_t n)
{
    unsigned char hdr[4];
    put_i32(hdr, (uint32_t)n);
    if (raw_write(c, hdr, 4)) return -1;
    return raw_write(c, payload, n);
}

/* Read one [int32 len][payload] field with the same exclusive convention. */
static unsigned char *krb_read_lp(smartwire_conn *c, int32_t *len_out)
{
    int32_t len;
    if (read_i32(c, &len)) return NULL;
    if (len < 0 || len > (1 << 20)) {
        nz_set_err(c, "Kerberos: implausible field length %d from server", len);
        return NULL;
    }
    unsigned char *buf = malloc((size_t)len + 1);
    if (!buf) { nz_set_err(c, "out of memory"); return NULL; }
    if (len && read_n(c, buf, (size_t)len)) { free(buf); return NULL; }
    *len_out = len;
    return buf;
}

/*
 * AUTH_REQ_KRB5 (code 2) — the legacy krb5_sendauth exchange. Everything
 * Kerberos-side is done BEFORE the first byte goes out: PROTOCOL.md is
 * explicit that a driver must fail rather than leave a half-written token on
 * the wire, which would desync the socket and make the server's error
 * unreadable.
 */
static int krb_auth_sendauth(smartwire_conn *c, const char *host)
{
    krb_state k;
    if (krb_begin(c, host, &k)) return -1;
    unsigned char *tok = NULL;
    size_t toklen = 0;
    int complete = 0;
    if (krb_step(c, &k, NULL, 0, &tok, &toklen, &complete, NULL)) { krb_end(&k); return -1; }
    const unsigned char *ap;
    size_t aplen;
    if (krb_strip_gss(c, tok, toklen, &ap, &aplen)) { free(tok); krb_end(&k); return -1; }

    /* The two strings are two SEPARATE length-prefixed fields, not one blob,
     * and both carry their trailing NUL inside the counted length (19 and 8) —
     * that is literally what MIT's krb5_sendauth() puts on the wire and what
     * NPS parses. */
    int werr = krb_write_lp(c, "KRB5_SENDAUTH_V1.0", 19)
            || krb_write_lp(c, "netezza", 8);
    if (werr) { free(tok); krb_end(&k); return -1; }

    /*
     * ★ ONE ACK BYTE, and it is easy to miss. The server answers the two
     * strings with a SINGLE byte (0 = accepted) before it will look at the
     * AP-REQ — confirmed by probing the socket between each write against
     * NPS 7.2. PROTOCOL.md originally documented only a 4-byte status word for
     * this whole direction (its capture had the ack byte folded into that
     * word); skipping this byte leaves every subsequent read one byte out of
     * phase, which shows up as a nonsense AP-REP length and then a hang. The
     * doc has been corrected to match these bytes.
     */
    int ack = read_byte(c);
    if (ack != 0) {
        nz_set_err(c, "Kerberos: server rejected the sendauth handshake "
                      "(ack byte 0x%02x) — the appliance may not have Kerberos "
                      "enabled for this database/user", ack);
        free(tok);
        krb_end(&k);
        return -1;
    }
    werr = krb_write_lp(c, ap, aplen);
    free(tok);
    if (werr) { krb_end(&k); return -1; }

    /* Then a status int32 (0 = the AP-REQ was accepted), then the AP-REP as a
     * length-prefixed field. A nonzero status means the ticket was refused;
     * report the code rather than blocking on an AP-REP that is not coming. */
    int32_t status;
    if (read_i32(c, &status)) { krb_end(&k); return -1; }
    if (status != 0) {
        nz_set_err(c, "Kerberos: appliance rejected the AP-REQ (status %d) — the "
                      "ticket is for the wrong service principal, or the "
                      "appliance's keytab does not match the KDC", status);
        krb_end(&k);
        return -1;
    }
    int32_t replen = 0;
    unsigned char *aprep = krb_read_lp(c, &replen);
    if (!aprep) { krb_end(&k); return -1; }
    if (replen == 0 || aprep[0] != 0x6f) {
        /* The reply must be a bare AP-REP ([APPLICATION 15]). Anything else
         * means the framing above drifted — fail loudly here instead of
         * feeding garbage to GSSAPI and blaming Kerberos for a wire bug. */
        nz_set_err(c, "Kerberos: expected a bare AP-REP (tag 0x6f), got %d bytes "
                      "starting 0x%02x", replen, replen ? aprep[0] : 0);
        free(aprep);
        krb_end(&k);
        return -1;
    }

    /* (#42) Complete mutual auth against the AP-REP, and make it a hard
     * requirement. The AP-REP is the ONLY proof that the peer holds the
     * service key: a rogue acceptor never validates our AP-REQ and can send
     * any blob tagged 0x6f, so "the server accepted the AP-REQ" proves
     * nothing about who the server is. A verification failure, an incomplete
     * context or a missing mutual flag therefore fails the connection. */
    size_t wraplen = 0;
    unsigned char *wrapped = krb_wrap_gss(aprep, (size_t)replen, &wraplen);
    free(aprep);
    if (!wrapped) { nz_set_err(c, "out of memory"); krb_end(&k); return -1; }
    unsigned char *more = NULL;
    size_t morelen = 0;
    sw_om32 flags = 0;
    int serr = krb_step(c, &k, wrapped, wraplen, &more, &morelen, &complete, &flags);
    free(more);
    free(wrapped);
    krb_end(&k);
    if (serr) {
        char why[sizeof c->err];
        memcpy(why, c->err, sizeof why);   /* c->err is always NUL-terminated */
        nz_set_err(c, "Kerberos: the server's AP-REP failed mutual-authentication "
                      "verification, so the server did not prove its identity; "
                      "refusing the connection (%s)", why);
        return -1;
    }
    if (!complete || !(flags & SW_GSS_MUTUAL_FLAG)) {
        nz_set_err(c, "Kerberos: mutual authentication did not complete after the "
                      "server's AP-REP (complete=%d, mutual=%d), so the server did "
                      "not prove its identity; refusing the connection",
                   complete, (flags & SW_GSS_MUTUAL_FLAG) ? 1 : 0);
        return -1;
    }
    return 0;   /* caller reads the standard 'R' + AUTH_REQ_OK next */
}

/*
 * AUTH_REQ_GSS (code 7) — PostgreSQL-style GSS-API exchange. Not the path
 * smartwire takes today (announcing CLIENT_TYPE ODBC gets code 2 on NPS 7.2),
 * implemented so a differently-configured appliance that offers 7 still works
 * instead of dying on "unsupported auth code 7". Tokens go out in NORMAL
 * message framing (send_msg, length includes itself); the server's reply
 * tokens come back as [int32 len][token] with the length excluding itself,
 * after an 'R' + AUTH_REQ_GSS_CONTINUE header.
 */
static int krb_auth_gss(smartwire_conn *c, const char *host)
{
    krb_state k;
    if (krb_begin(c, host, &k)) return -1;
    unsigned char *tok = NULL;
    size_t toklen = 0;
    int complete = 0;
    if (krb_step(c, &k, NULL, 0, &tok, &toklen, &complete, NULL)) { krb_end(&k); return -1; }
    if (send_msg(c, tok, toklen)) { free(tok); krb_end(&k); return -1; }
    free(tok);
    sw_om32 flags = 0;

    for (;;) {
        int t = read_byte(c);
        if (t != 'R') {
            nz_report_unexpected_frame(c, "GSS auth", 'R', t);
            krb_end(&k);
            return -1;
        }
        int32_t code;
        if (read_i32(c, &code)) { krb_end(&k); return -1; }
        /* The caller's post-auth loop copes with the stream resuming at 'K'
         * rather than 'R' because this branch has already consumed the
         * AUTH_REQ_OK header. (#42) AUTH_OK is only the server's claim: it is
         * accepted only once OUR context is complete with the mutual flag,
         * which proves the server holds the service key. */
        if (code == AUTH_OK) {
            krb_end(&k);
            if (!complete || !(flags & SW_GSS_MUTUAL_FLAG)) {
                nz_set_err(c, "GSS auth: server sent AUTH_OK before mutual "
                              "authentication completed (complete=%d, mutual=%d), "
                              "so the server did not prove its identity; refusing "
                              "the connection",
                           complete, (flags & SW_GSS_MUTUAL_FLAG) ? 1 : 0);
                return -1;
            }
            return 0;
        }
        if (code != AUTH_GSS_CONTINUE) {
            nz_set_err(c, "GSS auth: unexpected auth code %d (expected 8 or 0)", code);
            krb_end(&k);
            return -1;
        }
        int32_t inlen = 0;
        unsigned char *in = krb_read_lp(c, &inlen);
        if (!in) { krb_end(&k); return -1; }
        unsigned char *out = NULL;
        size_t outlen = 0;
        int serr = krb_step(c, &k, in, (size_t)inlen, &out, &outlen, &complete, &flags);
        free(in);
        if (serr) { krb_end(&k); return -1; }
        if (outlen && send_msg(c, out, outlen)) { free(out); krb_end(&k); return -1; }
        free(out);
    }
}

/* ---- connect -------------------------------------------------------------------- */

static int send_hs(smartwire_conn *c, unsigned opcode, const void *payload, size_t n)
{
    unsigned char buf[512];
    if (n + 2 > sizeof buf) { nz_set_err(c, "handshake message too long"); return -1; }
    put_i16(buf, opcode);
    memcpy(buf + 2, payload, n);
    return send_msg(c, buf, n + 2);
}

/*
 * The one real connect. `use_krb5` only says "the caller asked for Kerberos";
 * WHICH Kerberos exchange runs is decided by the code the server offers, so a
 * Kerberos connection to a password-configured user still fails with the
 * server's own message rather than a client-side guess.
 */
/* ---- TLS verification mode (GH #3) ---------------------------------------
 * Only compiled into a TLS-capable build: with -DSMARTWIRE_NO_TLS there is no
 * TLS path to verify, and an unused static would break the -Wall -Wextra clean
 * build that the zero-dependency variant is expected to keep. */
#ifndef SMARTWIRE_NO_TLS

#define TLS_VERIFY_NONE 0
#define TLS_VERIFY_CA   1
#define TLS_VERIFY_FULL 2

/* Map the ssl_verify string to a mode, or -1 if it is not a recognised value.
 * NULL means "not set": ssl_root_cert on its own implies "ca", because naming a
 * certificate to trust and then not verifying against it is never intended. */
static int tls_verify_mode(const char *ssl_verify, const char *ssl_root_cert)
{
    if (!ssl_verify || !*ssl_verify)
        return ssl_root_cert ? TLS_VERIFY_CA : TLS_VERIFY_NONE;
    if (strcmp(ssl_verify, "none") == 0) return TLS_VERIFY_NONE;
    if (strcmp(ssl_verify, "ca")   == 0) return TLS_VERIFY_CA;
    if (strcmp(ssl_verify, "full") == 0) return TLS_VERIFY_FULL;
    return -1;
}

/* Emitted once per PROCESS, not per connection: a pool opening hundreds of
 * connections must not bury the rest of the log, but the operator must still be
 * told the channel is unauthenticated. */
static void warn_unverified_tls_once(void)
{
    static int warned = 0;
    if (warned) return;
    warned = 1;
    fprintf(stderr, "smartwire: WARNING - TLS is encrypting this connection but "
            "NOT verifying the server certificate, so it is not protected "
            "against an active man-in-the-middle. Fix: set ssl_verify=\"ca\" "
            "and ssl_root_cert=<pem> in smartwire_opts, pinning the appliance "
            "certificate from <data-dir>/security/server-cert.pem.\n");
}

/* (#40) After a successful handshake in "ca" or "full" mode: the peer must
 * have presented a certificate, and OpenSSL must report it verified. An
 * anonymous suite completes with neither, and SSL_VERIFY_PEER alone does not
 * refuse it. Returns 0 when both hold, else -1 with c->err set. */
static int tls_require_peer_cert(smartwire_conn *c)
{
    X509 *pc = SSL_get1_peer_certificate(c->ssl);
    long vr = SSL_get_verify_result(c->ssl);
    X509_free(pc);
    if (!pc) {
        nz_set_err(c, "TLS peer presented no certificate (cipher %s), but "
                      "ssl_verify requires a verified server certificate; "
                      "refusing the connection",
                   SSL_get_cipher_name(c->ssl));
        return -1;
    }
    if (vr != X509_V_OK) {
        nz_set_err(c, "TLS peer certificate did not verify: %s",
                   X509_verify_cert_error_string(vr));
        return -1;
    }
    return 0;
}

/* (#134) 1 when the session key exchange is forward secret, else 0.
 * TLS 1.3 has only (EC)DHE key exchanges (OpenSSL reports NID_kx_any).
 * In TLS 1.2 a static RSA key exchange (NID_kx_rsa, for example
 * AES256-SHA256, which NPS 7.2 picks) and the PSK/SRP exchanges keep no
 * ephemeral key: whoever gets the server's long-term key can decrypt a
 * recorded session. So only the ephemeral exchanges count as forward secret. */
static int tls_session_forward_secret(SSL *ssl)
{
    if (SSL_version(ssl) >= TLS1_3_VERSION) return 1;
    const SSL_CIPHER *ci = SSL_get_current_cipher(ssl);
    if (!ci) return 0;
    switch (SSL_CIPHER_get_kx_nid(ci)) {
    case NID_kx_ecdhe: case NID_kx_dhe:
    case NID_kx_ecdhe_psk: case NID_kx_dhe_psk:
    case NID_kx_any:
        return 1;
    default:
        return 0;
    }
}

/* (#134) Emitted once per CONNECTION, unlike the unverified-TLS warning:
 * each session is a separate recording risk, and the owner decision is one
 * warning per connection. stderr is the channel the library already uses for
 * its other TLS warning; the program can read the same fact from
 * smartwire_tls_forward_secret(). No secret is written. */
static void warn_no_forward_secrecy(SSL *ssl)
{
    fprintf(stderr, "smartwire: WARNING - TLS session without forward secrecy "
            "(%s %s): a recorded session can be decrypted later with the "
            "server's RSA key; set require_forward_secrecy "
            "(SMARTWIRE_REQUIRE_FORWARD_SECRECY) to refuse such sessions\n",
            SSL_get_version(ssl), SSL_get_cipher_name(ssl));
}

#endif /* !SMARTWIRE_NO_TLS */

/* (#257) TCP keepalive of the login socket. 0 in a field = the default. */
typedef struct { int on, idle, interval, count; } sw_keepalive;
#define SW_KA_IDLE_DEFAULT 60
#define SW_KA_INTERVAL_DEFAULT 15
#define SW_KA_COUNT_DEFAULT 4

/* Resolve the option fields: 0 = default; <0 or past the range = an error
 * (-1 with err). The ranges are those of the Python driver (#306). */
static int sw_keepalive_resolve(const smartwire_opts *o, sw_keepalive *k, char *err, size_t errlen)
{
    k->on = !o || o->tcp_keepalive >= 0;
    k->idle = o && o->tcp_keepalive_idle ? o->tcp_keepalive_idle : SW_KA_IDLE_DEFAULT;
    k->interval = o && o->tcp_keepalive_interval ? o->tcp_keepalive_interval : SW_KA_INTERVAL_DEFAULT;
    k->count = o && o->tcp_keepalive_count ? o->tcp_keepalive_count : SW_KA_COUNT_DEFAULT;
    if (k->idle < 1 || k->idle > 32767) {
        snprintf(err, errlen, "tcp_keepalive_idle %d is out of range (1 to 32767 seconds)", k->idle);
        return -1;
    }
    if (k->interval < 1 || k->interval > 32767) {
        snprintf(err, errlen, "tcp_keepalive_interval %d is out of range (1 to 32767 seconds)", k->interval);
        return -1;
    }
    if (k->count < 1 || k->count > 127) {
        snprintf(err, errlen, "tcp_keepalive_count %d is out of range (1 to 127)", k->count);
        return -1;
    }
    return 0;
}

/* Set the options on fd. Off sets SO_KEEPALIVE to 0. A failed setsockopt is
 * an error (-1 with err), never a silent skip. A platform without an option
 * keeps the OS value for a default, and fails for a value the caller chose. */
static int sw_keepalive_apply(int fd, const sw_keepalive *k, int idle_set, int intvl_set,
                              int cnt_set, char *err, size_t errlen)
{
    int on = k->on ? 1 : 0;
    if (setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof on) < 0) {
        snprintf(err, errlen, "TCP keepalive: setsockopt SO_KEEPALIVE: %s", strerror(errno));
        return -1;
    }
    if (!on) return 0;
    struct { const char *name; int opt; int val; int chosen; } o[3] = {
#if defined(TCP_KEEPIDLE)
        { "TCP_KEEPIDLE", TCP_KEEPIDLE, k->idle, idle_set },
#elif defined(TCP_KEEPALIVE)
        { "TCP_KEEPALIVE", TCP_KEEPALIVE, k->idle, idle_set },      /* macOS: the idle time */
#else
        { "TCP_KEEPIDLE", -1, k->idle, idle_set },
#endif
#if defined(TCP_KEEPINTVL)
        { "TCP_KEEPINTVL", TCP_KEEPINTVL, k->interval, intvl_set },
#else
        { "TCP_KEEPINTVL", -1, k->interval, intvl_set },
#endif
#if defined(TCP_KEEPCNT)
        { "TCP_KEEPCNT", TCP_KEEPCNT, k->count, cnt_set },
#else
        { "TCP_KEEPCNT", -1, k->count, cnt_set },
#endif
    };
    for (int i = 0; i < 3; i++) {
        if (o[i].opt < 0) {
            if (!o[i].chosen) continue;                 /* the OS default stays */
            snprintf(err, errlen, "TCP keepalive: this platform has no %s, so a "
                     "non-default value cannot be set", o[i].name);
            return -1;
        }
        if (setsockopt(fd, IPPROTO_TCP, o[i].opt, &o[i].val, sizeof o[i].val) < 0) {
            snprintf(err, errlen, "TCP keepalive: setsockopt %s=%d: %s",
                     o[i].name, o[i].val, strerror(errno));
            return -1;
        }
    }
    return 0;
}

/* ---- session settings (#981; the contract is docs/session-settings.md) ------
 *
 * The catalog smartwire-drivers/session-settings.json is the only list of
 * settings. The library carries a byte copy of it (generated below; `make
 * check` fails when the copy differs). A site file named by
 * SMARTWIRE_SESSION_CATALOG replaces or adds rows. The settings of one
 * connection come from four sources, lowest first: the machine file, the
 * user file, the SMARTWIRE_SESSION_<NAME> environment variables and the
 * connection (smartwire_opts.session). Every name, value and file is
 * checked BEFORE any network I/O. After the login the library runs the SET
 * rows in rule_order. A failed SET closes the connection and fails the
 * connect, so no statement runs with a setting that is missing.
 */

/* BEGIN GENERATED session catalog (tools/gen_session_catalog.py) */
static const char sw_session_catalog_json[] =
    "{\012"
    "  \"_about\": \"Catalog of the session settings the SmartWire drivers may apply (#102). Rows are data: add or change a row, not code. A driver applies the active rows in rule_order. A name that is not here, or a row with is_active=false, is refused with its reason. A site can add rows with the file that SMARTWIRE_SESSION_CATALOG names. See docs/session-settings.md.\",\012"
    "  \"version\": 1,\012"
    "  \"settings\": [\012"
    "    {\012"
    "      \"rule_order\": 10,\012"
    "      \"name\": \"time_zone\",\012"
    "      \"aliases\": [\012"
    "        \"timezone\"\012"
    "      ],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET TIME ZONE {value}\",\012"
    "      \"show\": \"TIME ZONE\",\012"
    "      \"type\": \"timezone\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"NPS accepts ANY string and silently falls back to UTC for an unknown name or an offset such as +05:30 (measured). The driver accepts only an IANA zone name known to the client and refuses anything else.\"\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 20,\012"
    "      \"name\": \"client_application_name\",\012"
    "      \"aliases\": [\012"
    "        \"application_name\",\012"
    "        \"client_name\"\012"
    "      ],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET CLIENT_APPLICATION_NAME TO {value}\",\012"
    "      \"show\": \"CLIENT_APPLICATION_NAME\",\012"
    "      \"type\": \"string\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": 512,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"Printable ASCII only: the server stores the value in the session encoding (LATIN9 on the lab) and mangles non-ASCII text (measured). Longer than 512 is refused by the server.\"\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 30,\012"
    "      \"name\": \"client_workstation_name\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET CLIENT_WORKSTATION_NAME TO {value}\",\012"
    "      \"show\": \"CLIENT_WORKSTATION_NAME\",\012"
    "      \"type\": \"string\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": 512,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 40,\012"
    "      \"name\": \"client_user_id\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET CLIENT_USER_ID TO {value}\",\012"
    "      \"show\": \"CLIENT_USER_ID\",\012"
    "      \"type\": \"string\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": 512,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 50,\012"
    "      \"name\": \"client_accounting_string\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET CLIENT_ACCOUNTING_STRING TO {value}\",\012"
    "      \"show\": \"CLIENT_ACCOUNTING_STRING\",\012"
    "      \"type\": \"string\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": 512,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 60,\012"
    "      \"name\": \"priority\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"ALTER SESSION SET PRIORITY TO {value}\",\012"
    "      \"show\": null,\012"
    "      \"type\": \"enum\",\012"
    "      \"allowed\": [\012"
    "        \"LOW\",\012"
    "        \"NORMAL\",\012"
    "        \"HIGH\",\012"
    "        \"CRITICAL\"\012"
    "      ],\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"A value above the user's maximum priority fails with 'request exceeds maximum priority limit' (measured for HIGH and CRITICAL as a standard user); the connection then fails.\"\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 70,\012"
    "      \"name\": \"query_timeout\",\012"
    "      \"aliases\": [\012"
    "        \"statement_timeout\"\012"
    "      ],\012"
    "      \"apply\": \"client\",\012"
    "      \"sql_template\": null,\012"
    "      \"show\": null,\012"
    "      \"type\": \"int\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": 0,\012"
    "      \"max\": 2147483,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"Seconds; 0 means no limit. NPS has no QUERY_TIMEOUT or STATEMENT_TIMEOUT option (measured), so the driver cancels the statement with a CancelRequest (len 16, code 80877102, pid, key from the 'K' message) on a new connection to the same host and port. Measured: the query ends with 'Query was cancelled.' and the connection stays usable.\"\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 80,\012"
    "      \"name\": \"inlist_threshold\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET INLIST_THRESHOLD TO {value}\",\012"
    "      \"show\": \"INLIST_THRESHOLD\",\012"
    "      \"type\": \"int\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": 2,\012"
    "      \"max\": 2147483647,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"Server range [2 .. 2147483647] (measured); server default 5.\"\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 90,\012"
    "      \"name\": \"show_deleted_records\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET SHOW_DELETED_RECORDS TO {value}\",\012"
    "      \"show\": \"SHOW_DELETED_RECORDS\",\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 100,\012"
    "      \"name\": \"serializable\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET SERIALIZABLE TO {value}\",\012"
    "      \"show\": \"SERIALIZABLE\",\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 110,\012"
    "      \"name\": \"max_query_restarts\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET MAX_QUERY_RESTARTS TO {value}\",\012"
    "      \"show\": \"MAX_QUERY_RESTARTS\",\012"
    "      \"type\": \"int\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": 0,\012"
    "      \"max\": 2147483647,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"Server default 2; negative refused (measured).\"\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 200,\012"
    "      \"name\": \"enable_hashjoin\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET ENABLE_HASHJOIN TO {value}\",\012"
    "      \"show\": \"ENABLE_HASHJOIN\",\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 210,\012"
    "      \"name\": \"enable_mergejoin\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET ENABLE_MERGEJOIN TO {value}\",\012"
    "      \"show\": \"ENABLE_MERGEJOIN\",\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 220,\012"
    "      \"name\": \"enable_nestloop\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET ENABLE_NESTLOOP TO {value}\",\012"
    "      \"show\": \"ENABLE_NESTLOOP\",\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 230,\012"
    "      \"name\": \"enable_seqscan\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET ENABLE_SEQSCAN TO {value}\",\012"
    "      \"show\": \"ENABLE_SEQSCAN\",\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 240,\012"
    "      \"name\": \"enable_jit_stats\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET ENABLE_JIT_STATS TO {value}\",\012"
    "      \"show\": \"ENABLE_JIT_STATS\",\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 250,\012"
    "      \"name\": \"enable_jit_join\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET ENABLE_JIT_JOIN TO {value}\",\012"
    "      \"show\": \"ENABLE_JIT_JOIN\",\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 260,\012"
    "      \"name\": \"enable_factrel_planner\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET ENABLE_FACTREL_PLANNER TO {value}\",\012"
    "      \"show\": \"ENABLE_FACTREL_PLANNER\",\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 270,\012"
    "      \"name\": \"factrel_size_threshold\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET FACTREL_SIZE_THRESHOLD TO {value}\",\012"
    "      \"show\": \"FACTREL_SIZE_THRESHOLD\",\012"
    "      \"type\": \"number\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": 1000,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": \"2026-11-10\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"Server range [1000 .. 1.79769e+308] (measured); server default 1e+08.\"\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 900,\012"
    "      \"name\": \"datestyle\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET DATESTYLE TO {value}\",\012"
    "      \"show\": \"DATESTYLE\",\012"
    "      \"type\": \"enum\",\012"
    "      \"allowed\": [\012"
    "        \"ISO\"\012"
    "      ],\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": false,\012"
    "      \"status\": \"needs-implementation\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": null,\012"
    "      \"reason_excluded\": \"The drivers parse date and time text in the ISO style the server sends by default; another style would make them decode dates wrongly. Needs driver support for each style before it can be enabled.\",\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 910,\012"
    "      \"name\": \"client_encoding\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": \"SET CLIENT_ENCODING TO {value}\",\012"
    "      \"show\": \"CLIENT_ENCODING\",\012"
    "      \"type\": \"string\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [\012"
    "        \"7.2\",\012"
    "        \"11.2\"\012"
    "      ],\012"
    "      \"is_active\": false,\012"
    "      \"status\": \"needs-implementation\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": null,\012"
    "      \"reason_excluded\": \"The drivers decode text with a fixed encoding; changing it would corrupt strings. UTF8 is refused by NPS 7.2 and 11.2 (measured: 'Client encoding UTF8 is not supported'; current LATIN9).\",\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 950,\012"
    "      \"name\": \"enable_hashagg\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": null,\012"
    "      \"show\": null,\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [],\012"
    "      \"is_active\": false,\012"
    "      \"status\": \"rejected\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": null,\012"
    "      \"reason_excluded\": \"Not recognized by NPS 7.2.1.11-P2 or 11.2.1.10 (measured: \\\"Option 'ENABLE_HASHAGG' is not recognized\\\").\",\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 951,\012"
    "      \"name\": \"enable_zmap_join\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": null,\012"
    "      \"show\": null,\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [],\012"
    "      \"is_active\": false,\012"
    "      \"status\": \"rejected\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": null,\012"
    "      \"reason_excluded\": \"Not recognized by NPS 7.2.1.11-P2 or 11.2.1.10 (measured: \\\"Option 'ENABLE_ZMAP_JOIN' is not recognized\\\").\",\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 952,\012"
    "      \"name\": \"enable_subquery_cleanup\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": null,\012"
    "      \"show\": null,\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [],\012"
    "      \"is_active\": false,\012"
    "      \"status\": \"rejected\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": null,\012"
    "      \"reason_excluded\": \"Not recognized by NPS 7.2.1.11-P2 or 11.2.1.10 (measured: \\\"Option 'ENABLE_SUBQUERY_CLEANUP' is not recognized\\\").\",\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 953,\012"
    "      \"name\": \"num_stages\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": null,\012"
    "      \"show\": null,\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [],\012"
    "      \"is_active\": false,\012"
    "      \"status\": \"rejected\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": null,\012"
    "      \"reason_excluded\": \"Not recognized by NPS 7.2.1.11-P2 or 11.2.1.10 (measured: \\\"Option 'NUM_STAGES' is not recognized\\\").\",\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 954,\012"
    "      \"name\": \"enable_limit_pushdown\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": null,\012"
    "      \"show\": null,\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [],\012"
    "      \"is_active\": false,\012"
    "      \"status\": \"rejected\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": null,\012"
    "      \"reason_excluded\": \"Not recognized by NPS 7.2.1.11-P2 or 11.2.1.10 (measured: \\\"Option 'ENABLE_LIMIT_PUSHDOWN' is not recognized\\\").\",\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 955,\012"
    "      \"name\": \"enable_predicate_propagation\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": null,\012"
    "      \"show\": null,\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [],\012"
    "      \"is_active\": false,\012"
    "      \"status\": \"rejected\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": null,\012"
    "      \"reason_excluded\": \"Not recognized by NPS 7.2.1.11-P2 or 11.2.1.10 (measured: \\\"Option 'ENABLE_PREDICATE_PROPAGATION' is not recognized\\\").\",\012"
    "      \"notes\": null\012"
    "    },\012"
    "    {\012"
    "      \"rule_order\": 956,\012"
    "      \"name\": \"client_min_messages\",\012"
    "      \"aliases\": [],\012"
    "      \"apply\": \"set\",\012"
    "      \"sql_template\": null,\012"
    "      \"show\": null,\012"
    "      \"type\": \"bool\",\012"
    "      \"allowed\": null,\012"
    "      \"min\": null,\012"
    "      \"max\": null,\012"
    "      \"max_length\": null,\012"
    "      \"nps_versions\": [],\012"
    "      \"is_active\": false,\012"
    "      \"status\": \"rejected\",\012"
    "      \"source\": \"probe 2026-11-10 on NPS 7.2.1.11-P2 and 11.2.1.10: SET, SHOW, bad value\",\012"
    "      \"first_seen\": \"2026-11-10\",\012"
    "      \"last_confirmed\": null,\012"
    "      \"reason_excluded\": \"Not recognized by NPS 7.2.1.11-P2 or 11.2.1.10 (measured: \\\"Option 'CLIENT_MIN_MESSAGES' is not recognized\\\").\",\012"
    "      \"notes\": null\012"
    "    }\012"
    "  ]\012"
    "}\012";
/* END GENERATED session catalog */

/* ASCII case-blind "s starts with pre": strncasecmp() follows the locale. */
static int sw_ascii_istarts(const char *s, const char *pre)
{
    for (; *pre; s++, pre++) {
        unsigned char x = (unsigned char)*s, y = (unsigned char)*pre;
        if (x >= 'A' && x <= 'Z') x = (unsigned char)(x + 32);
        if (y >= 'A' && y <= 'Z') y = (unsigned char)(y + 32);
        if (x != y) return 0;
    }
    return 1;
}

static int sw_is_blank(char ch)
{
    return ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' || ch == '\f' || ch == '\v';
}

/* ---- a small JSON reader (RFC 8259), for the catalog files only ---- */

enum { SWJ_NULL, SWJ_BOOL, SWJ_NUM, SWJ_STR, SWJ_ARR, SWJ_OBJ };
typedef struct sw_json {
    int t;
    int b;                     /* SWJ_BOOL */
    double num;                /* SWJ_NUM */
    int is_int;                /* SWJ_NUM written with no '.', 'e' or 'E' */
    char *s;                   /* SWJ_STR, NUL-ended (a \u0000 is refused) */
    struct sw_json **items;    /* the values of SWJ_ARR and SWJ_OBJ */
    char **keys;               /* the keys of SWJ_OBJ */
    int n;
} sw_json;

static void swj_free(sw_json *j)
{
    if (!j) return;
    for (int i = 0; i < j->n; i++) {
        swj_free(j->items[i]);
        if (j->keys) free(j->keys[i]);
    }
    free(j->items); free(j->keys); free(j->s);
    free(j);
}

typedef struct { const char *p, *end; const char *err; int depth; } swj_in;

static void swj_ws(swj_in *in)
{
    while (in->p < in->end && (*in->p == ' ' || *in->p == '\t' || *in->p == '\n' || *in->p == '\r'))
        in->p++;
}

static int swj_hex4(const char *p, unsigned *out)
{
    unsigned v = 0;
    for (int i = 0; i < 4; i++) {
        char ch = p[i];
        v <<= 4;
        if (ch >= '0' && ch <= '9') v |= (unsigned)(ch - '0');
        else if (ch >= 'a' && ch <= 'f') v |= (unsigned)(ch - 'a' + 10);
        else if (ch >= 'A' && ch <= 'F') v |= (unsigned)(ch - 'A' + 10);
        else return -1;
    }
    *out = v;
    return 0;
}

static char *swj_string(swj_in *in)
{
    static const char esc_in[] = "\"\\/bfnrt", esc_out[] = "\"\\/\b\f\n\r\t";
    nz_buf b = {0};
    in->p++;                                        /* the opening quote */
    while (in->p < in->end && *in->p != '"') {
        unsigned char ch = (unsigned char)*in->p++;
        if (ch < 0x20) { in->err = "a control character in a string"; goto bad; }
        if (ch != '\\') { if (buf_putc(&b, (char)ch)) goto oom; continue; }
        if (in->p >= in->end) break;
        char e = *in->p++;
        const char *simple = e ? strchr(esc_in, e) : NULL;
        if (simple) {
            if (buf_putc(&b, esc_out[simple - esc_in])) goto oom;
            continue;
        }
        unsigned cp;
        if (e != 'u' || in->end - in->p < 4 || swj_hex4(in->p, &cp)) {
            in->err = "a bad escape in a string"; goto bad;
        }
        in->p += 4;
        if (cp >= 0xD800 && cp <= 0xDBFF) {         /* a surrogate pair */
            unsigned lo;
            if (in->end - in->p < 6 || in->p[0] != '\\' || in->p[1] != 'u' ||
                swj_hex4(in->p + 2, &lo) || lo < 0xDC00 || lo > 0xDFFF) {
                in->err = "a lone surrogate in a string"; goto bad;
            }
            in->p += 6;
            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
            char t[4] = { (char)(0xF0 | (cp >> 18)), (char)(0x80 | ((cp >> 12) & 0x3F)),
                          (char)(0x80 | ((cp >> 6) & 0x3F)), (char)(0x80 | (cp & 0x3F)) };
            if (buf_put(&b, t, 4)) goto oom;
            continue;
        }
        if (cp >= 0xDC00 && cp <= 0xDFFF) { in->err = "a lone surrogate in a string"; goto bad; }
        if (cp == 0) { in->err = "a NUL character in a string"; goto bad; }
        if (buf_put_cp(&b, cp)) goto oom;
    }
    if (in->p >= in->end) { in->err = "a string with no end"; goto bad; }
    in->p++;                                        /* the closing quote */
    if (!b.p && buf_put(&b, "", 0)) goto oom;
    if (sw_utf8_bad_at((const unsigned char *)b.p, b.len) != b.len) {
        in->err = "a string that is not valid UTF-8"; goto bad;
    }
    return b.p;
oom:
    in->err = "out of memory";
bad:
    free(b.p);
    return NULL;
}

static int swj_push(sw_json *j, sw_json *v, char *key)
{
    sw_json **ni = realloc(j->items, sizeof *ni * (size_t)(j->n + 1));
    if (!ni) return -1;
    j->items = ni;
    if (j->t == SWJ_OBJ) {
        char **nk = realloc(j->keys, sizeof *nk * (size_t)(j->n + 1));
        if (!nk) return -1;
        j->keys = nk;
        j->keys[j->n] = key;
    }
    j->items[j->n++] = v;
    return 0;
}

static sw_json *swj_value(swj_in *in)
{
    swj_ws(in);
    if (in->p >= in->end) { in->err = "the text ends early"; return NULL; }
    if (in->depth >= 64) { in->err = "the values are nested too deep"; return NULL; }
    sw_json *j = calloc(1, sizeof *j);
    if (!j) { in->err = "out of memory"; return NULL; }
    in->depth++;
    char ch = *in->p;
    if (ch == '{' || ch == '[') {
        j->t = ch == '{' ? SWJ_OBJ : SWJ_ARR;
        char close = ch == '{' ? '}' : ']';
        in->p++;
        swj_ws(in);
        if (in->p < in->end && *in->p == close) { in->p++; goto done; }
        for (;;) {
            char *key = NULL;
            swj_ws(in);
            if (j->t == SWJ_OBJ) {
                if (in->p >= in->end || *in->p != '"') { in->err = "an object key must be a string"; goto bad; }
                if (!(key = swj_string(in))) goto bad;
                for (int i = 0; i < j->n; i++)
                    if (strcmp(j->keys[i], key) == 0) { free(key); in->err = "a key is given twice"; goto bad; }
                swj_ws(in);
                if (in->p >= in->end || *in->p != ':') { free(key); in->err = "':' is missing"; goto bad; }
                in->p++;
            }
            sw_json *v = swj_value(in);
            if (!v) { free(key); goto bad; }
            if (swj_push(j, v, key)) { swj_free(v); free(key); in->err = "out of memory"; goto bad; }
            swj_ws(in);
            if (in->p < in->end && *in->p == ',') { in->p++; continue; }
            if (in->p < in->end && *in->p == close) { in->p++; break; }
            in->err = "',' or the end of the list is missing";
            goto bad;
        }
    } else if (ch == '"') {
        j->t = SWJ_STR;
        if (!(j->s = swj_string(in))) goto bad;
    } else if (in->end - in->p >= 4 && memcmp(in->p, "true", 4) == 0) {
        j->t = SWJ_BOOL; j->b = 1; in->p += 4;
    } else if (in->end - in->p >= 5 && memcmp(in->p, "false", 5) == 0) {
        j->t = SWJ_BOOL; in->p += 5;
    } else if (in->end - in->p >= 4 && memcmp(in->p, "null", 4) == 0) {
        j->t = SWJ_NULL; in->p += 4;
    } else if (ch == '-' || sw_isdigit(ch)) {
        /* -?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)? */
        const char *s = in->p, *q = in->p;
        if (*q == '-') q++;
        if (q < in->end && *q == '0') q++;
        else if (q < in->end && *q >= '1' && *q <= '9') while (q < in->end && sw_isdigit(*q)) q++;
        else { in->err = "a bad number"; goto bad; }
        j->is_int = 1;
        if (q < in->end && *q == '.') {
            q++; j->is_int = 0;
            if (q >= in->end || !sw_isdigit(*q)) { in->err = "a bad number"; goto bad; }
            while (q < in->end && sw_isdigit(*q)) q++;
        }
        if (q < in->end && (*q == 'e' || *q == 'E')) {
            q++; j->is_int = 0;
            if (q < in->end && (*q == '+' || *q == '-')) q++;
            if (q >= in->end || !sw_isdigit(*q)) { in->err = "a bad number"; goto bad; }
            while (q < in->end && sw_isdigit(*q)) q++;
        }
        char t[64];
        if ((size_t)(q - s) >= sizeof t) { in->err = "a number that is too long"; goto bad; }
        memcpy(t, s, (size_t)(q - s)); t[q - s] = 0;
        if (sw_parse_double(t, &j->num) || !isfinite(j->num)) { in->err = "a bad number"; goto bad; }
        j->t = SWJ_NUM;
        in->p = q;
    } else {
        in->err = "an unexpected character";
        goto bad;
    }
done:
    in->depth--;
    return j;
bad:
    in->depth--;
    swj_free(j);
    return NULL;
}

/* Parse the whole text. NULL with *err set on a failure. */
static sw_json *swj_parse(const char *text, size_t len, const char **err)
{
    swj_in in = { text, text + len, NULL, 0 };
    sw_json *j = swj_value(&in);
    if (j) {
        swj_ws(&in);
        if (in.p != in.end) { swj_free(j); j = NULL; in.err = "text after the end of the value"; }
    }
    *err = in.err ? in.err : "a bad value";
    return j;
}

static const sw_json *swj_get(const sw_json *o, const char *key)
{
    if (!o || o->t != SWJ_OBJ) return NULL;
    for (int i = 0; i < o->n; i++) if (strcmp(o->keys[i], key) == 0) return o->items[i];
    return NULL;
}

/* ---- catalog rows ---- */

typedef struct {
    int rule_order;
    char *name;
    char **aliases; int naliases;
    int client;                /* apply = "client" */
    char *sql_template;        /* apply = "set" */
    char *type;
    char **allowed; int nallowed;
    int has_min, has_max; double min, max;
    int has_maxlen; double max_length;
    int is_active;
    char *reason;              /* reason_excluded */
} sw_srow;

typedef struct { sw_srow *rows; int n; } sw_scat;

static void sw_scat_free(sw_scat *k)
{
    for (int i = 0; i < k->n; i++) {
        sw_srow *r = &k->rows[i];
        free(r->name); free(r->sql_template); free(r->type); free(r->reason);
        for (int a = 0; a < r->naliases; a++) free(r->aliases[a]);
        for (int a = 0; a < r->nallowed; a++) free(r->allowed[a]);
        free(r->aliases); free(r->allowed);
    }
    free(k->rows);
    memset(k, 0, sizeof *k);
}

/* The one name function (section 3): trim, lower case, and '-', '.' and
 * spaces become '_'. Every lookup uses it on both sides. It changes ASCII
 * only, so the locale of the host program cannot change a match. */
static void sw_norm_name(const char *in, char *out, size_t cap)
{
    while (sw_is_blank(*in)) in++;
    size_t n = strlen(in);
    while (n && sw_is_blank(in[n - 1])) n--;
    size_t o = 0;
    for (size_t i = 0; i < n && o + 1 < cap; i++) {
        char ch = in[i];
        if (ch >= 'A' && ch <= 'Z') ch = (char)(ch + 32);
        if (ch == '-' || ch == '.' || ch == ' ') ch = '_';
        out[o++] = ch;
    }
    out[o] = 0;
}

static int sw_name_eq(const char *a, const char *b)
{
    char x[256], y[256];
    sw_norm_name(a, x, sizeof x);
    sw_norm_name(b, y, sizeof y);
    return strcmp(x, y) == 0;
}

static char *sw_jstrdup(const sw_json *j, int *oom)
{
    if (!j || j->t != SWJ_STR) return NULL;
    char *s = strdup(j->s);
    if (!s) *oom = 1;
    return s;
}

/* The load-time rules of sections 2 and 9.1.2 to 9.1.4. */
static int sw_scat_load(const char *text, size_t len, const char *label, const char *path,
                        sw_scat *out, char *err, size_t errlen)
{
    memset(out, 0, sizeof *out);
    const char *jerr;
    sw_json *root = swj_parse(text, len, &jerr);
    if (!root) {
        snprintf(err, errlen, "cannot read the session catalog %s %s: %s", label, path, jerr);
        return -1;
    }
    const sw_json *list = swj_get(root, "settings");
    if (!list || list->t != SWJ_ARR) {
        snprintf(err, errlen, "the session catalog %s %s has no 'settings' list", label, path);
        swj_free(root);
        return -1;
    }
    out->rows = calloc(list->n ? (size_t)list->n : 1, sizeof *out->rows);
    if (!out->rows) goto oom;
    for (int i = 0; i < list->n; i++) {
        const sw_json *row = list->items[i];
        const sw_json *name = swj_get(row, "name"), *apply = swj_get(row, "apply"),
                      *order = swj_get(row, "rule_order"), *act = swj_get(row, "is_active"),
                      *al = swj_get(row, "aliases");
        if (row->t != SWJ_OBJ || !name || name->t != SWJ_STR || !apply || apply->t != SWJ_STR ||
            (strcmp(apply->s, "set") && strcmp(apply->s, "client")) ||
            !order || order->t != SWJ_NUM || !order->is_int || fabs(order->num) > 1e9 ||
            !act || act->t != SWJ_BOOL || (al && al->t != SWJ_ARR && al->t != SWJ_NULL)) {
            snprintf(err, errlen, "the session catalog %s %s: row %d needs name, rule_order, "
                     "apply ('set' or 'client') and is_active", label, path, i);
            goto bad;
        }
        int oom = 0;
        sw_srow *r = &out->rows[out->n++];
        r->rule_order = (int)order->num;
        r->name = sw_jstrdup(name, &oom);
        r->client = strcmp(apply->s, "client") == 0;
        r->is_active = act->b;
        r->sql_template = sw_jstrdup(swj_get(row, "sql_template"), &oom);
        r->type = sw_jstrdup(swj_get(row, "type"), &oom);
        r->reason = sw_jstrdup(swj_get(row, "reason_excluded"), &oom);
        if (oom) goto oom;
        if (al && al->t == SWJ_ARR) {
            r->aliases = calloc(al->n ? (size_t)al->n : 1, sizeof(char *));
            if (!r->aliases) goto oom;
            for (int a = 0; a < al->n; a++) {
                if (al->items[a]->t != SWJ_STR) {
                    snprintf(err, errlen, "the session catalog %s %s: row '%s': an alias is not "
                             "a string", label, path, r->name);
                    goto bad;
                }
                if (!(r->aliases[r->naliases] = strdup(al->items[a]->s))) goto oom;
                r->naliases++;
            }
        }
        const sw_json *mn = swj_get(row, "min"), *mx = swj_get(row, "max"), *ml = swj_get(row, "max_length");
        if (mn && mn->t == SWJ_NUM) { r->has_min = 1; r->min = mn->num; }
        if (mx && mx->t == SWJ_NUM) { r->has_max = 1; r->max = mx->num; }
        if (ml && ml->t == SWJ_NUM) { r->has_maxlen = 1; r->max_length = ml->num; }
        /* (9.1.2) This library implements one client setting. Any other
         * client row would be accepted and then do nothing. */
        if (r->client && !sw_name_eq(r->name, "query_timeout")) {
            snprintf(err, errlen, "session setting '%s': apply=client is not implemented by this "
                     "driver (the session catalog %s %s)", r->name, label, path);
            goto bad;
        }
        /* (9.1.3) A template is SET or ALTER SESSION SET with {value} once,
         * and holds nothing that could end the statement or open a quote:
         * the literal is the only text that changes. */
        if (!r->client && (r->sql_template || r->is_active)) {
            const char *t = r->sql_template;
            const char *v1 = t ? strstr(t, "{value}") : NULL;
            const char *why = NULL;
            if (!v1 || strstr(v1 + 1, "{value}")) why = "sql_template must contain {value} exactly once";
            else if (!sw_ascii_istarts(t, "SET ") && !sw_ascii_istarts(t, "ALTER SESSION SET "))
                why = "sql_template must start with SET or ALTER SESSION SET";
            else if (strchr(t, ';')) why = "sql_template must not contain ';'";
            else if (strchr(t, '\'')) why = "sql_template must not contain \"'\"";
            else if (strchr(t, '"')) why = "sql_template must not contain '\"'";
            else if (strstr(t, "--")) why = "sql_template must not contain '--'";
            else if (strstr(t, "/*")) why = "sql_template must not contain '/*'";
            if (why) {
                snprintf(err, errlen, "the session catalog %s %s: row '%s': %s", label, path, r->name, why);
                goto bad;
            }
        }
        const sw_json *alw = swj_get(row, "allowed");
        int is_enum = r->type && strcmp(r->type, "enum") == 0;
        if (alw && alw->t == SWJ_ARR) {
            r->allowed = calloc(alw->n ? (size_t)alw->n : 1, sizeof(char *));
            if (!r->allowed) goto oom;
            for (int a = 0; a < alw->n; a++) {
                const sw_json *v = alw->items[a];
                int word = v->t == SWJ_STR && v->s[0];
                for (const char *p = word ? v->s : ""; *p; p++)
                    if (!(sw_isdigit(*p) || *p == '_' || (*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z')))
                        word = 0;
                /* (9.1.4) An enum value goes into SQL bare: a plain word only. */
                if (is_enum && !word) {
                    snprintf(err, errlen, "the session catalog %s %s: row '%s': an allowed value is "
                             "not a plain word ([A-Za-z0-9_]+)", label, path, r->name);
                    goto bad;
                }
                if (v->t != SWJ_STR) continue;
                if (!(r->allowed[r->nallowed] = strdup(v->s))) goto oom;
                r->nallowed++;
            }
        }
    }
    swj_free(root);
    return 0;
oom:
    snprintf(err, errlen, "session catalog: out of memory");
bad:
    swj_free(root);
    sw_scat_free(out);
    return -1;
}

/* The shipped catalog: parsed and checked once per process (9.8). */
static pthread_once_t sw_ship_once = PTHREAD_ONCE_INIT;
static sw_scat sw_ship;
static int sw_ship_bad;
static char sw_ship_err[256];
static void sw_ship_load(void)
{
    if (sw_scat_load(sw_session_catalog_json, sizeof sw_session_catalog_json - 1, "shipped",
                     "(session-settings.json)", &sw_ship, sw_ship_err, sizeof sw_ship_err))
        sw_ship_bad = 1;
}

/* ---- file trust (sections 4.1 and 9.5, POSIX) ---- */

/* The uid that must own the machine file and the site catalog. A test
 * changes it, as the Python driver's MACHINE_FILE_OWNER_UID. */
static uid_t sw_machine_owner_uid = 0;

/* Check and open a session file or a site catalog. Neither the file nor
 * its folder may be a symbolic link. The checks run on the open file (the
 * file that is read), so nobody can exchange it between check and read: a
 * regular file, not group-writable or world-writable, owned by root
 * (machine trust) or by root or this user (user trust), by numeric uid.
 * Returns an open fd, -2 when the file does not exist, or -1 with err set. */
static int sw_open_trusted(const char *path, const char *kind, int machine_trust,
                           char *err, size_t errlen)
{
    struct stat lst, st, dst;
    if (lstat(path, &lst) != 0) {
        if (errno == ENOENT) return -2;
        snprintf(err, errlen, "cannot read the %s session file %s: %s", kind, path, strerror(errno));
        return -1;
    }
    if (S_ISLNK(lst.st_mode)) {
        snprintf(err, errlen, "the %s session file %s is refused: it is a symbolic link", kind, path);
        return -1;
    }
    char dir[4096];
    snprintf(dir, sizeof dir, "%s", path);
    char *slash = strrchr(dir, '/');
    if (slash == dir) dir[1] = 0;
    else if (slash) *slash = 0;
    else snprintf(dir, sizeof dir, ".");
    if (lstat(dir, &dst) != 0) {
        snprintf(err, errlen, "cannot read the folder of the %s session file %s: %s", kind, path,
                 strerror(errno));
        return -1;
    }
    if (S_ISLNK(dst.st_mode)) {
        snprintf(err, errlen, "the %s session file %s is refused: its folder %s is a symbolic link",
                 kind, path, dir);
        return -1;
    }
    /* O_NONBLOCK: a FIFO in place of the file must not block the open. */
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) {
        snprintf(err, errlen, "cannot read the %s session file %s: %s", kind, path, strerror(errno));
        return -1;
    }
    char why[160] = "";
    if (fstat(fd, &st) != 0)
        snprintf(why, sizeof why, "fstat: %s", strerror(errno));
    else if (!S_ISREG(st.st_mode))
        snprintf(why, sizeof why, "it is not a regular file");
    else if (st.st_mode & (S_IWGRP | S_IWOTH))
        snprintf(why, sizeof why, "it is group-writable or world-writable");
    else if (st.st_uid != sw_machine_owner_uid && (machine_trust || st.st_uid != geteuid()))
        snprintf(why, sizeof why, "it is owned by uid %ld, not %s", (long)st.st_uid,
                 machine_trust ? "root" : "the current user");
    if (why[0]) {
        snprintf(err, errlen, "the %s session file %s is refused: %s", kind, path, why);
        close(fd);
        return -1;
    }
    return fd;
}

/* Read the whole open file (at most 1 MiB), which must be UTF-8 with no
 * NUL byte. Returns a NUL-ended malloc'd text, or NULL with err set. */
static char *sw_read_text(int fd, const char *kind, const char *path, size_t *len_out,
                          char *err, size_t errlen)
{
    nz_buf b = {0};
    char t[4096];
    for (;;) {
        ssize_t n = read(fd, t, sizeof t);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) {
            snprintf(err, errlen, "cannot read the %s session file %s: %s", kind, path, strerror(errno));
            free(b.p);
            return NULL;
        }
        if (n == 0) break;
        if (b.len + (size_t)n > 1024 * 1024 || buf_put(&b, t, (size_t)n)) {
            snprintf(err, errlen, "cannot read the %s session file %s: it is larger than 1 MiB "
                     "or the memory is full", kind, path);
            free(b.p);
            return NULL;
        }
    }
    if (!b.p && buf_put(&b, "", 0)) { snprintf(err, errlen, "session settings: out of memory"); return NULL; }
    size_t bad = sw_utf8_bad_at((const unsigned char *)b.p, b.len);
    if (bad != b.len || strlen(b.p) != b.len) {
        snprintf(err, errlen, "cannot read the %s session file %s: %s at byte offset %zu", kind, path,
                 bad != b.len ? "the text is not valid UTF-8" : "a NUL byte",
                 bad != b.len ? bad : strlen(b.p));
        free(b.p);
        return NULL;
    }
    *len_out = b.len;
    return b.p;
}

/* ---- values (sections 5 and 9.3) ---- */

/* The IANA zone names that the client's time zone database knows, once per
 * process (9.8): every TZif file under TZDIR or /usr/share/zoneinfo. */
static pthread_once_t sw_tz_once = PTHREAD_ONCE_INIT;
static char **sw_tz_names;
static int sw_tz_n, sw_tz_cap;

static void sw_tz_walk(const char *root, const char *rel, int depth)
{
    if (depth > 4) return;
    char dirp[4096];
    snprintf(dirp, sizeof dirp, "%s%s%s", root, *rel ? "/" : "", rel);
    DIR *d = opendir(dirp);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (e->d_name[0] == '.') continue;
        /* posix/ and right/ repeat every zone, and posixrules is no zone:
         * the Python zoneinfo list leaves them out too. */
        if (!*rel && (strcmp(e->d_name, "posix") == 0 || strcmp(e->d_name, "right") == 0 ||
                      strcmp(e->d_name, "posixrules") == 0))
            continue;
        char relp[1024], full[4096];
        snprintf(relp, sizeof relp, "%s%s%s", rel, *rel ? "/" : "", e->d_name);
        snprintf(full, sizeof full, "%s/%s", root, relp);
        struct stat st;
        if (stat(full, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) { sw_tz_walk(root, relp, depth + 1); continue; }
        if (!S_ISREG(st.st_mode)) continue;
        int fd = open(full, O_RDONLY | O_CLOEXEC);
        if (fd < 0) continue;
        char magic[4];
        ssize_t n = read(fd, magic, 4);
        close(fd);
        if (n != 4 || memcmp(magic, "TZif", 4) != 0) continue;
        if (sw_tz_n == sw_tz_cap) {
            int cap = sw_tz_cap ? sw_tz_cap * 2 : 512;
            char **np = realloc(sw_tz_names, sizeof *np * (size_t)cap);
            if (!np) break;
            sw_tz_names = np; sw_tz_cap = cap;
        }
        if ((sw_tz_names[sw_tz_n] = strdup(relp))) sw_tz_n++;
    }
    closedir(d);
}

static void sw_tz_load(void)
{
    const char *dir = getenv("TZDIR");
    sw_tz_walk(dir && *dir == '/' ? dir : "/usr/share/zoneinfo", "", 0);
}

/* (9.3) NPS falls back to UTC in silence for an offset, so the library
 * refuses every name that matches
 * (?i)(^[+\-0-9])|((^|/)(gmt|utc|ut|uct)[+\-]?[0-9])|[+] */
static int sw_tz_is_offset(const char *t)
{
    if (*t == '+' || *t == '-' || sw_isdigit(*t) || strchr(t, '+')) return 1;
    static const char *const pre[] = {"gmt", "utc", "uct", "ut"};
    for (const char *p = t; *p; p++) {
        if (p != t && p[-1] != '/') continue;
        for (int k = 0; k < 4; k++) {
            if (!sw_ascii_istarts(p, pre[k])) continue;
            const char *q = p + strlen(pre[k]);
            if (*q == '+' || *q == '-') q++;
            if (sw_isdigit(*q)) return 1;
        }
    }
    return 0;
}

/* (9.9.5) The number literal: the integer digits when the value is
 * integral and below 1e15, else the shortest round-trip digits in
 * scientific form (1e15, 1.5e20, 1e-7). Every driver sends the same text. */
static void sw_number_literal(double v, char *out, size_t cap)
{
    if (fabs(v) < 1e15 && v == (double)(long long)v) {
        snprintf(out, cap, "%lld", (long long)v);
        return;
    }
    char t[64] = "";
    locale_t cl = newlocale(LC_NUMERIC_MASK, "C", (locale_t)0);
    locale_t old = cl ? uselocale(cl) : (locale_t)0;
    for (int p = 0; p <= 16; p++) {
        snprintf(t, sizeof t, "%.*e", p, v);
        if (strtod(t, NULL) == v) break;
    }
    if (cl) { uselocale(old); freelocale(cl); }
    /* t is "[-]d[.ddd]e[+-]xx": drop the trailing zeros of the digits, the
     * '+' and the leading zeros of the exponent. */
    char *e = strchr(t, 'e');
    if (!e) { snprintf(out, cap, "%s", t); return; }
    *e = 0;
    char *exp = e + 1;
    if (strchr(t, '.')) {
        size_t n = strlen(t);
        while (n && t[n - 1] == '0') t[--n] = 0;
        if (n && t[n - 1] == '.') t[--n] = 0;
    }
    int neg = *exp == '-';
    if (*exp == '+' || *exp == '-') exp++;
    while (*exp == '0' && exp[1]) exp++;
    snprintf(out, cap, "%se%s%s", t, neg ? "-" : "", exp);
}

/* Check value against its row and build the SQL literal from the checked
 * value only (section 5). Returns a malloc'd literal, or NULL with err set.
 * *ival gets the value of an int row (query_timeout uses it). */
static char *sw_session_literal(const sw_srow *r, const char *value, const char *source,
                                long long *ival, char *err, size_t errlen)
{
#define SBAD(...) do { char w_[384]; snprintf(w_, sizeof w_, __VA_ARGS__); \
        snprintf(err, errlen, "session setting '%s': %s (from %s)", r->name, w_, source); \
        free(text); free(lit); return NULL; } while (0)
    const char *kind = r->type ? r->type : "";
    char *lit = NULL;
    /* A string value stays as given; every other value is trimmed. */
    const char *s = value;
    size_t n = strlen(s);
    if (strcmp(kind, "string") != 0) {
        while (sw_is_blank(*s)) { s++; n--; }
        while (n && sw_is_blank(s[n - 1])) n--;
    }
    char *text = malloc(n + 1);
    if (!text) { snprintf(err, errlen, "session settings: out of memory"); return NULL; }
    memcpy(text, s, n);
    text[n] = 0;
    size_t litcap = 2 * n + 64;
    lit = malloc(litcap);
    if (!lit) SBAD("out of memory");

    if (strcmp(kind, "bool") == 0) {
        static const char *const yes[] = {"true", "on", "1", "yes"}, *const no[] = {"false", "off", "0", "no"};
        for (int i = 0; i < 4; i++) {
            if (sw_ascii_ieq(text, yes[i])) { snprintf(lit, litcap, "TRUE"); free(text); return lit; }
            if (sw_ascii_ieq(text, no[i])) { snprintf(lit, litcap, "FALSE"); free(text); return lit; }
        }
        SBAD("'%.64s' is not true/false/on/off/1/0/yes/no", text);
    }
    /* (9.9.2) A long number is refused before any parse. */
    if ((strcmp(kind, "int") == 0 || strcmp(kind, "number") == 0) && n > 64)
        SBAD("%zu characters is too long for a number", n);
    if (strcmp(kind, "int") == 0) {
        const char *p = text + (text[0] == '+' || text[0] == '-');
        int ok = sw_isdigit(*p);
        for (const char *q = p; *q; q++) if (!sw_isdigit(*q)) ok = 0;
        if (!ok) SBAD("'%s' is not a decimal integer", text);
        errno = 0;
        long long v = strtoll(text, NULL, 10);
        if (errno == ERANGE) SBAD("'%s' does not fit in a 64-bit integer", text);
        if (r->has_min && (double)v < r->min) SBAD("%lld is less than the minimum %.17g", v, r->min);
        if (r->has_max && (double)v > r->max) SBAD("%lld is more than the maximum %.17g", v, r->max);
        snprintf(lit, litcap, "%lld", v);
        if (ival) *ival = v;
        free(text);
        return lit;
    }
    if (strcmp(kind, "number") == 0) {
        /* ^[+-]?([0-9]+(\.[0-9]*)?|\.[0-9]+)([eE][+-]?[0-9]+)?$ */
        const char *p = text + (text[0] == '+' || text[0] == '-');
        int digits = 0;
        while (sw_isdigit(*p)) { p++; digits++; }
        if (*p == '.') { p++; while (sw_isdigit(*p)) { p++; digits++; } }
        if (digits && (*p == 'e' || *p == 'E')) {
            p++;
            if (*p == '+' || *p == '-') p++;
            if (!sw_isdigit(*p)) digits = 0;
            while (sw_isdigit(*p)) p++;
        }
        if (!digits || *p) SBAD("'%s' is not a decimal number", text);
        double v;
        if (sw_parse_double(text[0] == '+' ? text + 1 : text, &v) || !isfinite(v))
            SBAD("'%s' is not a finite number", text);
        if (r->has_min && v < r->min) SBAD("%s is less than the minimum %.17g", text, r->min);
        if (r->has_max && v > r->max) SBAD("%s is more than the maximum %.17g", text, r->max);
        sw_number_literal(v, lit, litcap);
        free(text);
        return lit;
    }
    if (strcmp(kind, "enum") == 0) {
        for (int i = 0; i < r->nallowed; i++)
            if (sw_ascii_ieq(text, r->allowed[i])) {
                size_t k = 0;
                for (const char *q = r->allowed[i]; *q && k + 1 < litcap; q++)
                    lit[k++] = (char)(*q >= 'a' && *q <= 'z' ? *q - 32 : *q);
                lit[k] = 0;
                free(text);
                return lit;
            }
        char list[256] = "";
        for (int i = 0; i < r->nallowed; i++) {
            size_t used = strlen(list);
            snprintf(list + used, sizeof list - used, "%s%s", i ? ", " : "", r->allowed[i]);
        }
        SBAD("'%.64s' is not one of %s", text, list);
    }
    if (strcmp(kind, "string") == 0) {
        for (const unsigned char *q = (const unsigned char *)text; *q; q++)
            if (*q < 0x20 || *q > 0x7E)
                SBAD("only printable ASCII (0x20..0x7E) is accepted, not byte 0x%02x", *q);
        if (r->has_maxlen && (double)n > r->max_length)
            SBAD("%zu characters is more than the maximum %.0f", n, r->max_length);
        /* The quote is doubled, so the value can never end the literal. */
        size_t k = 0;
        lit[k++] = '\'';
        for (const char *q = text; *q; q++) {
            if (*q == '\'') lit[k++] = '\'';
            lit[k++] = *q;
        }
        lit[k++] = '\'';
        lit[k] = 0;
        free(text);
        return lit;
    }
    if (strcmp(kind, "timezone") == 0) {
        if (sw_tz_is_offset(text))
            SBAD("'%.64s' is an offset; give an IANA zone name such as Europe/Warsaw", text);
        const char *canon = NULL;
        if (sw_ascii_ieq(text, "utc")) canon = "UTC";
        else if (sw_ascii_ieq(text, "etc/utc")) canon = "Etc/UTC";
        else {
            pthread_once(&sw_tz_once, sw_tz_load);
            for (int i = 0; i < sw_tz_n && !canon; i++)
                if (sw_ascii_ieq(text, sw_tz_names[i])) canon = sw_tz_names[i];
            if (!canon)
                SBAD("'%.64s' is not a time zone name that this client knows%s", text,
                     sw_tz_n ? "" : " (the client has no time zone database: install the tzdata package)");
        }
        /* The literal is the canonical spelling from the zone list, never
         * the input; a name with a quote is refused. */
        if (strlen(canon) + 3 > litcap || strchr(canon, '\'')) SBAD("the zone name cannot be quoted");
        snprintf(lit, litcap, "'%s'", canon);
        free(text);
        return lit;
    }
    SBAD("the catalog type '%s' is not supported by this driver", kind);
#undef SBAD
}

/* ---- sources and the resolve step (sections 4 and 9.2) ---- */

typedef struct {
    const sw_srow *row;
    char *value;               /* the given text */
    char *source;              /* where it came from, for every error */
    char *lit;                 /* the checked SQL literal */
    long long ival;            /* the value of an int row */
} sw_spick;

typedef struct {
    sw_scat site;              /* the site rows, when a site catalog is set */
    const sw_srow **index;     /* the rows of the merged catalog */
    int nindex;
    sw_spick *picks;           /* the chosen value of each setting */
    int npicks;
} sw_sres;

static void sw_sres_free(sw_sres *s)
{
    sw_scat_free(&s->site);
    free(s->index);
    for (int i = 0; i < s->npicks; i++) {
        free(s->picks[i].value); free(s->picks[i].source); free(s->picks[i].lit);
    }
    free(s->picks);
    memset(s, 0, sizeof *s);
}

/* The row of a name or an alias, or NULL. */
static const sw_srow *sw_slookup(const sw_sres *s, const char *name)
{
    for (int i = 0; i < s->nindex; i++) {
        const sw_srow *r = s->index[i];
        if (sw_name_eq(r->name, name)) return r;
        for (int a = 0; a < r->naliases; a++)
            if (sw_name_eq(r->aliases[a], name)) return r;
    }
    return NULL;
}

/* Merge (9.1.5, 9.9.6): a site row replaces the shipped row with the same
 * normalised name, or adds a row. After the merge no two rows may share a
 * normalised name or alias. */
static int sw_sindex(sw_sres *s, char *err, size_t errlen)
{
    int cap = sw_ship.n + s->site.n;
    s->index = calloc(cap ? (size_t)cap : 1, sizeof *s->index);
    if (!s->index) { snprintf(err, errlen, "session settings: out of memory"); return -1; }
    for (int i = 0; i < sw_ship.n; i++) {
        int replaced = 0;
        for (int j = 0; j < s->site.n && !replaced; j++)
            replaced = sw_name_eq(sw_ship.rows[i].name, s->site.rows[j].name);
        if (!replaced) s->index[s->nindex++] = &sw_ship.rows[i];
    }
    for (int j = 0; j < s->site.n; j++) s->index[s->nindex++] = &s->site.rows[j];
    for (int i = 0; i < s->nindex; i++)
        for (int x = -1; x < s->index[i]->naliases; x++) {
            const char *a = x < 0 ? s->index[i]->name : s->index[i]->aliases[x];
            for (int j = i + 1; j < s->nindex; j++)
                for (int y = -1; y < s->index[j]->naliases; y++) {
                    const char *b = y < 0 ? s->index[j]->name : s->index[j]->aliases[y];
                    if (sw_name_eq(a, b)) {
                        char k[256];
                        sw_norm_name(a, k, sizeof k);
                        snprintf(err, errlen, "the session catalog: the name '%s' is used by both "
                                 "'%s' and '%s'", k, s->index[i]->name, s->index[j]->name);
                        return -1;
                    }
                }
        }
    return 0;
}

/* One source: the name of setting i is names[i * stride], its value
 * values[i * stride]. Refuses an unknown name, an inactive row and a
 * setting given twice in this source (by name or alias). A value replaces
 * the value of a lower source. */
static int sw_ssource(sw_sres *s, const char *source, int n, const char *const *names,
                      const char *const *values, int stride, char *err, size_t errlen)
{
    for (int i = 0; i < n; i++) {
        const char *name = names[i * stride], *value = values[i * stride];
        const sw_srow *r = sw_slookup(s, name);
        if (!r) {
            snprintf(err, errlen, "unknown session setting '%s' (from %s)", name, source);
            return -1;
        }
        if (!r->is_active) {
            snprintf(err, errlen, "session setting '%s' is not enabled: %s (from %s)", name,
                     r->reason ? r->reason : "None", source);
            return -1;
        }
        for (int j = 0; j < i; j++)
            if (sw_slookup(s, names[j * stride]) == r) {
                snprintf(err, errlen, "session setting '%s' is given twice in %s (as '%s' and '%s')",
                         r->name, source, names[j * stride], name);
                return -1;
            }
        sw_spick *p = NULL;
        for (int k = 0; k < s->npicks; k++) if (s->picks[k].row == r) p = &s->picks[k];
        if (!p) {
            sw_spick *np = realloc(s->picks, sizeof *np * (size_t)(s->npicks + 1));
            if (!np) { snprintf(err, errlen, "session settings: out of memory"); return -1; }
            s->picks = np;
            p = &s->picks[s->npicks++];
            memset(p, 0, sizeof *p);
            p->row = r;
        }
        free(p->value); free(p->source);
        p->value = strdup(value);
        p->source = strdup(source);
        if (!p->value || !p->source) { snprintf(err, errlen, "session settings: out of memory"); return -1; }
    }
    return 0;
}

typedef struct { char *name; int line; int nk, capk; const char **kv; } sw_ini_sec;

/* [host:port/database], as the Python driver: (.+):([0-9]+)/(.+) on the
 * trimmed name, with the last such ':' (a greedy host), case-insensitive. */
static int sw_ini_matches(const char *sec, const char *host, int port, const char *database)
{
    char t[512];
    while (sw_is_blank(*sec)) sec++;
    snprintf(t, sizeof t, "%s", sec);
    size_t n = strlen(t);
    while (n && sw_is_blank(t[n - 1])) t[--n] = 0;
    for (char *colon = strrchr(t, ':'); colon; ) {
        char *q = colon + 1;
        long pv = 0;
        int nd = 0;
        while (sw_isdigit(*q) && nd < 7) { pv = pv * 10 + (*q - '0'); q++; nd++; }
        if (colon > t && nd && !sw_isdigit(*q) && *q == '/' && q[1]) {
            *colon = 0;
            int ok = sw_ascii_ieq(t, host) && pv == port && sw_ascii_ieq(q + 1, database);
            *colon = ':';
            return ok;
        }
        *colon = 0;                       /* try the ':' before this one */
        char *prev = strrchr(t, ':');
        *colon = ':';
        colon = prev;
    }
    return 0;
}

/* One INI file (section 4.1): every [default] section, then the one
 * section [host:port/database] that matches this target. Each section is
 * its own source (9.2). A missing file is no error. */
static int sw_sfile(sw_sres *s, const char *path, const char *kind, int machine_trust,
                    const char *host, int port, const char *database, char *err, size_t errlen)
{
    int fd = sw_open_trusted(path, kind, machine_trust, err, errlen);
    if (fd == -2) return 0;
    if (fd < 0) return -1;
    size_t len;
    char *text = sw_read_text(fd, kind, path, &len, err, errlen);
    close(fd);
    if (!text) return -1;
    sw_ini_sec *sec = NULL;
    int nsec = 0, rc = -1, lineno = 0;
    /* (#1033 review) The Python driver reads these files with configparser,
     * so this parser follows its rules: an indented line continues the
     * value of the key above it (indent_level is the indent of the last
     * key or header line; cur is the slot of that key's value, or NULL),
     * and blank lines inside a value stay as line breaks. A continued
     * value is a new string; owned keeps them for the free. */
    size_t indent_level = (size_t)-1;
    const char **cur = NULL;
    int pend_blank = 0;
    char **owned = NULL;
    int nowned = 0;
    for (char *line = text; line; ) {
        char *nl = strchr(line, '\n');
        if (nl) *nl = 0;
        char *next = nl ? nl + 1 : NULL;
        lineno++;
        char *start = line, *p = line;
        line = next;
        while (sw_is_blank(*p)) p++;
        size_t indent = (size_t)(p - start);           /* configparser counts characters */
        size_t n = strlen(p);
        while (n && sw_is_blank(p[n - 1])) p[--n] = 0;
        if (*p == '#' || *p == ';') continue;          /* a comment changes nothing */
        if (!*p) { if (cur) pend_blank++; continue; }  /* a line break, if a value goes on */
        if (cur && indent > indent_level) {
            /* configparser joins the lines of a value with '\n'. */
            size_t ol = strlen(*cur);
            char *jv = malloc(ol + (size_t)pend_blank + 1 + n + 1);
            char **no = realloc(owned, sizeof *no * (size_t)(nowned + 1));
            if (!jv || !no) { free(jv); if (no) owned = no; goto oom; }
            owned = no;
            memcpy(jv, *cur, ol);
            memset(jv + ol, '\n', (size_t)pend_blank + 1);
            memcpy(jv + ol + pend_blank + 1, p, n + 1);
            owned[nowned++] = jv;
            *cur = jv;
            pend_blank = 0;
            continue;
        }
        indent_level = indent;
        cur = NULL;
        pend_blank = 0;
        if (*p == '[') {
            /* configparser: the name ends at the first ']'. It ignores the
             * text after it; this parser accepts only a comment there, so
             * that "[default] priority = low" cannot lose its key. */
            char *close_b = strchr(p, ']');
            if (!close_b || close_b == p + 1) {
                snprintf(err, errlen, "cannot parse the %s session file %s: line %d: a bad "
                         "[section] header", kind, path, lineno);
                goto out;
            }
            char *tail = close_b + 1;
            while (sw_is_blank(*tail)) tail++;
            if (*tail && *tail != '#' && *tail != ';') {
                snprintf(err, errlen, "cannot parse the %s session file %s: line %d: text after "
                         "the [section] header (only a '#' or ';' comment may follow it)",
                         kind, path, lineno);
                goto out;
            }
            *close_b = 0;
            for (int k = 0; k < nsec; k++)
                if (strcmp(sec[k].name, p + 1) == 0) {
                    snprintf(err, errlen, "cannot parse the %s session file %s: line %d: section "
                             "[%s] is given twice", kind, path, lineno, p + 1);
                    goto out;
                }
            sw_ini_sec *ns = realloc(sec, sizeof *ns * (size_t)(nsec + 1));
            if (!ns) goto oom;
            sec = ns;
            memset(&sec[nsec], 0, sizeof *sec);
            sec[nsec].name = p + 1;
            sec[nsec++].line = lineno;
            continue;
        }
        if (!nsec) {
            snprintf(err, errlen, "cannot parse the %s session file %s: line %d: no [section] "
                     "header before it", kind, path, lineno);
            goto out;
        }
        char *eq = strchr(p, '=');
        if (!eq || eq == p) {
            snprintf(err, errlen, "cannot parse the %s session file %s: line %d: not 'key = value'",
                     kind, path, lineno);
            goto out;
        }
        char *kend = eq;
        while (kend > p && sw_is_blank(kend[-1])) kend--;
        *kend = 0;
        char *v = eq + 1;
        while (sw_is_blank(*v)) v++;
        sw_ini_sec *cs = &sec[nsec - 1];
        for (int k = 0; k < cs->nk; k++)
            if (sw_ascii_ieq(cs->kv[2 * k], p)) {
                snprintf(err, errlen, "cannot parse the %s session file %s: line %d: the key '%s' "
                         "is given twice in section [%s]", kind, path, lineno, p, cs->name);
                goto out;
            }
        if (cs->nk == cs->capk) {
            int cap = cs->capk ? cs->capk * 2 : 8;
            const char **nk = realloc(cs->kv, sizeof *nk * (size_t)(2 * cap));
            if (!nk) goto oom;
            cs->kv = nk; cs->capk = cap;
        }
        cs->kv[2 * cs->nk] = p;
        cs->kv[2 * cs->nk + 1] = v;
        cur = &cs->kv[2 * cs->nk + 1];
        cs->nk++;
    }
    int target = -1;
    for (int k = 0; k < nsec; k++) {
        if (!sw_ini_matches(sec[k].name, host, port, database)) continue;
        if (target >= 0) {
            snprintf(err, errlen, "the %s session file %s: sections [%s] (line %d) and [%s] (line %d) "
                     "both match this connection", kind, path, sec[target].name, sec[target].line,
                     sec[k].name, sec[k].line);
            goto out;
        }
        target = k;
    }
    for (int pass = 0; pass < 2; pass++)
        for (int k = 0; k < nsec; k++) {
            char nm[256];
            sw_norm_name(sec[k].name, nm, sizeof nm);
            int is_default = strcmp(nm, "default") == 0;
            if (pass == 0 ? !is_default : k != target) continue;
            /* (#1033 review) An empty section has no key array (NULL):
             * skip it, so that no offset is applied to a NULL pointer. */
            if (!sec[k].nk) continue;
            size_t sl = strlen(kind) + strlen(path) + strlen(sec[k].name) + 16;
            char *source = malloc(sl);
            if (!source) goto oom;
            snprintf(source, sl, "%s file %s [%s]", kind, path, sec[k].name);
            int src = sw_ssource(s, source, sec[k].nk, sec[k].kv, sec[k].kv + 1, 2, err, errlen);
            free(source);
            if (src) goto out;
        }
    rc = 0;
    goto out;
oom:
    snprintf(err, errlen, "session settings: out of memory");
out:
    for (int k = 0; k < nsec; k++) free(sec[k].kv);
    free(sec);
    for (int k = 0; k < nowned; k++) free(owned[k]);
    free(owned);
    free(text);
    return rc;
}

/* A macOS dynamic library has no direct access to environ (Apple's
 * environ(7)): it must ask _NSGetEnviron(). */
#ifdef __APPLE__
#include <crt_externs.h>
#define sw_environ (*_NSGetEnviron())
#else
extern char **environ;
#define sw_environ environ
#endif

/* Resolve and check the settings of one connection: pairs is the
 * NULL-ended name, value list of smartwire_opts.session, or NULL. Returns
 * 0, or -1 with err set. No network I/O. */
static int sw_session_resolve(const char *host, int port, const char *database,
                              const char *const *pairs, sw_sres *s, char *err, size_t errlen)
{
    memset(s, 0, sizeof *s);
    pthread_once(&sw_ship_once, sw_ship_load);
    if (sw_ship_bad) { snprintf(err, errlen, "%s", sw_ship_err); return -1; }
    /* (9.9.1) The trust check of each file runs on every connect. The site
     * catalog is also parsed on every connect: it is small, and a parse
     * cache would need its own invalidation. */
    const char *site = getenv("SMARTWIRE_SESSION_CATALOG");
    if (site && *site) {
        int fd = sw_open_trusted(site, "site catalog", 1, err, errlen);
        if (fd == -2)
            snprintf(err, errlen, "cannot read the session catalog named by "
                     "SMARTWIRE_SESSION_CATALOG %s: the file does not exist", site);
        if (fd < 0) return -1;
        size_t len;
        char *text = sw_read_text(fd, "site catalog", site, &len, err, errlen);
        close(fd);
        if (!text) return -1;
        int rc = sw_scat_load(text, len, "named by SMARTWIRE_SESSION_CATALOG", site, &s->site, err, errlen);
        free(text);
        if (rc) return -1;
    }
    if (sw_sindex(s, err, errlen)) goto bad;

    /* 1 and 2: the machine file and the user file. With no HOME there is
     * no user file (9.4); an empty override switches a file off. */
    char uf[4096] = "";
    const char *mf = "/etc/smartwire/session.conf", *e;
    const char *home = getenv("HOME");
    if (home && *home) snprintf(uf, sizeof uf, "%s/.smartwire/session.conf", home);
    if ((e = getenv("SMARTWIRE_SESSION_MACHINE_FILE"))) mf = e;
    if ((e = getenv("SMARTWIRE_SESSION_USER_FILE"))) snprintf(uf, sizeof uf, "%s", e);
    for (int f = 0; f < 2; f++) {
        const char *path = f ? uf : mf;
        if (!*path) continue;
        if (path[0] != '/') {
            snprintf(err, errlen, "the session file path '%s' is not absolute", path);
            goto bad;
        }
        if (sw_sfile(s, path, f ? "user" : "machine", !f, host, port, database, err, errlen))
            goto bad;
    }

    /* 3: SMARTWIRE_SESSION_<NAME>, except the three path variables */
    {
        int n = 0, cap = 0, rc = 0;
        const char **kv = NULL;
        char **keys = NULL;
        for (char **ep = sw_environ; ep && *ep; ep++) {
            if (strncmp(*ep, "SMARTWIRE_SESSION_", 18) != 0) continue;
            const char *eqp = strchr(*ep, '=');
            if (!eqp) continue;
            size_t kl = (size_t)(eqp - *ep);
            if ((kl == 25 && memcmp(*ep, "SMARTWIRE_SESSION_CATALOG", 25) == 0) ||
                (kl == 30 && memcmp(*ep, "SMARTWIRE_SESSION_MACHINE_FILE", 30) == 0) ||
                (kl == 27 && memcmp(*ep, "SMARTWIRE_SESSION_USER_FILE", 27) == 0)) continue;
            if (n == cap) {
                cap = cap ? cap * 2 : 8;
                const char **nkv = realloc(kv, sizeof *nkv * (size_t)(2 * cap));
                if (nkv) kv = nkv;
                char **nkeys = nkv ? realloc(keys, sizeof *nkeys * (size_t)cap) : NULL;
                if (nkeys) keys = nkeys;
                if (!nkv || !nkeys) { rc = -1; break; }
            }
            if (!(keys[n] = strndup(*ep + 18, kl - 18))) { rc = -1; break; }
            kv[2 * n] = keys[n];
            kv[2 * n + 1] = eqp + 1;
            n++;
        }
        if (rc) snprintf(err, errlen, "session settings: out of memory");
        else if (n) rc = sw_ssource(s, "environment SMARTWIRE_SESSION_*", n, kv, kv + 1, 2, err, errlen);
        for (int i = 0; i < n; i++) free(keys[i]);
        free(keys);
        free(kv);
        if (rc) goto bad;
    }

    /* 4: the connection */
    if (pairs) {
        int n = 0;
        for (; pairs[2 * n]; n++)
            if (!pairs[2 * n + 1]) {
                snprintf(err, errlen, "session setting '%s': the value is NULL (from "
                         "smartwire_opts.session)", pairs[2 * n]);
                goto bad;
            }
        if (sw_ssource(s, "smartwire_opts.session", n, pairs, pairs + 1, 2, err, errlen)) goto bad;
    }

    /* Check every value, then order the picks by rule_order (stable). */
    for (int i = 0; i < s->npicks; i++) {
        sw_spick *p = &s->picks[i];
        if (!(p->lit = sw_session_literal(p->row, p->value, p->source, &p->ival, err, errlen)))
            goto bad;
        /* (#1033 review) The connection holds query_timeout in milliseconds
         * in an int. A site catalog can raise the max of the row, and
         * ival * 1000 would then overflow the int. */
        if (p->row->client && (p->ival < 0 || p->ival > INT_MAX / 1000)) {
            snprintf(err, errlen, "session setting '%s': %lld seconds is outside 0 to %d, the "
                     "range that this library can hold (from %s)", p->row->name, p->ival,
                     INT_MAX / 1000, p->source);
            goto bad;
        }
    }
    for (int i = 1; i < s->npicks; i++) {
        sw_spick t = s->picks[i];
        int j = i;
        for (; j > 0 && s->picks[j - 1].row->rule_order > t.row->rule_order; j--)
            s->picks[j] = s->picks[j - 1];
        s->picks[j] = t;
    }
    return 0;
bad:
    sw_sres_free(s);
    return -1;
}

/* After the login: run each SET row in rule_order, one statement each. A
 * failed SET is never skipped: the caller closes the connection. Returns
 * 0, or -1 with err set. */
static int sw_session_apply(smartwire_conn *c, const sw_sres *s, char *err, size_t errlen)
{
    for (int i = 0; i < s->npicks; i++) {
        const sw_spick *p = &s->picks[i];
        if (p->row->client) continue;
        const char *t = p->row->sql_template, *v = strstr(t, "{value}");
        size_t sl = strlen(t) + strlen(p->lit) + 1;
        char *sql = malloc(sl);
        if (!sql) { snprintf(err, errlen, "session settings: out of memory"); return -1; }
        snprintf(sql, sl, "%.*s%s%s", (int)(v - t), t, p->lit, v + 7);
        smartwire_result *r = smartwire_query(c, sql);
        free(sql);
        if (!r) {
            snprintf(err, errlen, "session setting '%s' failed: %s (from %s)", p->row->name,
                     c->err, p->source);
            return -1;
        }
        smartwire_result_free(r);
    }
    return 0;
}

/* (#948) The char_varchar_encoding values, the same spellings as the Python
 * driver. The match ignores case. */
/* (#1063) json_encoding: NULL and "auto" are the rule of the contract. An
 * unknown value (also "") fails the connect: it never falls back in
 * silence. Returns 0, or -1 with errbuf set. */
static int sw_json_enc_parse(const char *v, int *out, char *errbuf, size_t errlen)
{
    static const struct { const char *name; int enc; } names[] = {
        { "auto", SW_JSON_AUTO }, { "utf8", SW_JSON_UTF8 }, { "utf-8", SW_JSON_UTF8 },
        { "latin9", SW_JSON_LATIN9 }, { "latin-9", SW_JSON_LATIN9 },
        { "iso-8859-15", SW_JSON_LATIN9 },
    };
    *out = SW_JSON_AUTO;
    if (!v) return 0;
    for (size_t i = 0; i < sizeof names / sizeof names[0]; i++)
        if (sw_ascii_ieq(v, names[i].name)) { *out = names[i].enc; return 0; }
    if (errbuf && errlen) {
        char shown[64];
        sw_utf8_cut(shown, sizeof shown, v);
        snprintf(errbuf, errlen, "json_encoding: unknown value \"%s\" (use auto, utf8 or "
                 "latin9); nothing was sent", shown);
    }
    return -1;
}

static const struct { const char *name; int enc; } sw_cv_enc_names[] = {
    { "latin9", SW_ENC_LATIN9 }, { "latin-9", SW_ENC_LATIN9 }, { "iso-8859-15", SW_ENC_LATIN9 },
    { "latin1", SW_ENC_LATIN1 }, { "latin", SW_ENC_LATIN1 }, { "iso-8859-1", SW_ENC_LATIN1 },
    { "utf8", SW_ENC_UTF8 }, { "utf-8", SW_ENC_UTF8 },
};

/* (#948) NULL is the default, LATIN9. An unknown value is an error: a
 * silent fall back to LATIN9 would give wrong characters with no sign. */
static int sw_cv_enc_parse(const char *v, int *out, char *errbuf, size_t errlen)
{
    *out = SW_ENC_LATIN9;
    if (!v) return 0;
    for (size_t i = 0; i < sizeof sw_cv_enc_names / sizeof sw_cv_enc_names[0]; i++)
        if (sw_ascii_ieq(v, sw_cv_enc_names[i].name)) {
            *out = sw_cv_enc_names[i].enc;
            return 0;
        }
    snprintf(errbuf, errlen, "invalid char_varchar_encoding \"%.64s\"; allowed values: "
             "latin9 (default), latin-9, iso-8859-15, latin1, latin, iso-8859-1, utf8, "
             "utf-8; no connection was opened", v);
    return -1;
}

static smartwire_conn *nz_connect(const char *host, int port, const char *database,
                    const char *user, const char *password, int use_krb5,
                    int security_level, const char *ssl_verify,
                    const char *ssl_root_cert, const char *local_data_dir,
                    unsigned int flags, const smartwire_opts *kopts,
                    char *errbuf, size_t errlen)
{
#define FAIL(...) do { \
        snprintf(errbuf, errlen, __VA_ARGS__); \
        sw_sres_free(&sres); \
        if (c) { smartwire_close(c); } else if (fd >= 0) close(fd); \
        return NULL; } while (0)

    smartwire_conn *c = NULL;
    int fd = -1;
    sw_sres sres;                      /* (#981) the session settings */
    memset(&sres, 0, sizeof sres);
    /* (#275) NULL arguments fail with an error, never a crash. */
    char nobuf[8];
    if (!errbuf || !errlen) { errbuf = nobuf; errlen = sizeof nobuf; }
    if (!host || !database || !user) {
        snprintf(errbuf, errlen, "smartwire connect: %s is NULL",
                 !host ? "host" : !database ? "database" : "user");
        return NULL;
    }
    /* (#747) A port outside 1..65535 was passed to getaddrinfo as text: 70000
     * became 4464, and zero or less became 5480 here. The login then went to
     * another service. Refuse it before any I/O, and never pick a default. */
    if (port < 1 || port > 65535) {
        snprintf(errbuf, errlen, "port must be an integer from 1 to 65535 (got %d); nothing was sent", port);
        return NULL;
    }
    /* (#494) Refuse a level outside 0..3 before any I/O. -1 used to connect
     * in cleartext without an error (the caller lost encryption without
     * notice), and 4 or more reached the server, which answered with a byte
     * that names neither the cause nor the valid range. */
    if (security_level < 0 || security_level > 3) {
        snprintf(errbuf, errlen,
                 "smartwire connect: security_level must be 0 to 3 (got %d)",
                 security_level);
        return NULL;
    }
    /* (#494) A named root certificate that cannot be read is a caller error at
     * every level. At level 0 or 1 the client never asks for TLS, so the old
     * code reached the server, got 'N' and blamed the server or an attacker
     * for what was a missing file. */
    if (ssl_root_cert) {
        FILE *rf = fopen(ssl_root_cert, "r");
        if (!rf) {
            snprintf(errbuf, errlen, "ssl_root_cert=\"%s\" cannot be read: %s",
                     ssl_root_cert, strerror(errno));
            return NULL;
        }
        fclose(rf);
    }
    /* (#257) Check the keepalive values before any network I/O. kopts is
     * NULL for the positional entry points: the defaults. */
    sw_keepalive ka;
    if (sw_keepalive_resolve(kopts, &ka, errbuf, errlen)) return NULL;
    /* (#948) Check char_varchar_encoding before any network I/O. */
    int cv_enc;
    int json_enc;                                   /* (#1063) before any network I/O */
    if (sw_json_enc_parse(kopts ? kopts->json_encoding : NULL, &json_enc, errbuf, errlen))
        return NULL;
    if (sw_cv_enc_parse(kopts ? kopts->char_varchar_encoding : NULL, &cv_enc,
                        errbuf, errlen)) return NULL;
    /* (#134 amendment) The flag demands TLS: cleartext is worse than a
     * non-forward-secret TLS session. security_level 1 never asks for TLS,
     * so refuse it before any network I/O. */
#define SW_FS_NEEDS_TLS "require_forward_secrecy needs a TLS session, but the " \
        "server declined TLS (or the security level allows cleartext); the " \
        "connection was closed before authentication."
    if ((flags & SMARTWIRE_REQUIRE_FORWARD_SECRECY) && security_level == 1) {
        snprintf(errbuf, errlen, "%s (security_level 1 never asks for TLS; "
                 "use security_level 3)", SW_FS_NEEDS_TLS);
        return NULL;
    }
    /* (#134 amendment 2) At "prefer unsecured" the server would answer 'N'
     * even when it offers TLS, and the flag would refuse a server that can
     * do TLS. So ask for TLS like "prefer secured" (2). */
    if ((flags & SMARTWIRE_REQUIRE_FORWARD_SECRECY) && security_level == 0)
        security_level = 2;
    /* (#752) A certificate check (ssl_verify other than "none", or an
     * ssl_root_cert) needs a TLS session. Level 1 never asks for TLS, so the
     * two options contradict each other: refuse here, before any network
     * I/O. Before, the server answered 'N' and the error blamed an on-path
     * attacker. At level 0 ask for TLS like "prefer secured" (2), or the
     * server answers 'N' even when it offers TLS. */
    {
        int cert_check = (ssl_verify && *ssl_verify && strcmp(ssl_verify, "none") != 0)
                         || ssl_root_cert;
        if (cert_check && security_level == 1) {
            snprintf(errbuf, errlen, "ssl_verify or ssl_root_cert needs TLS, but "
                     "security_level=1 allows only cleartext; use security_level 2 "
                     "or 3, or remove the certificate setting (no connection was opened)");
            return NULL;
        }
#ifndef SMARTWIRE_NO_TLS
        if (cert_check && security_level == 0)
            security_level = 2;
#endif
    }
#ifdef SMARTWIRE_NO_TLS
    /* Accepted and ignored in the zero-dependency build: there is no TLS path
     * to verify, and the server-requires-TLS case already fails explicitly
     * below. Keeping the parameters means one signature for both variants. */
    (void)ssl_verify;
    (void)ssl_root_cert;
    (void)flags;   /* the cleartext checks of the flag below apply in both builds */
#endif

    /* (#981) Resolve and check the session settings before any network
     * I/O: a bad name, value or file fails here, and no socket opens. Only
     * smartwire_connect_opts2() passes connection settings; the files and
     * the environment apply to every entry point. */
    if (sw_session_resolve(host, port, database, kopts ? kopts->session : NULL, &sres,
                           errbuf, errlen))
        return NULL;

    /* resolve + connect */
    struct addrinfo hints = {0}, *ai = NULL;
    hints.ai_socktype = SOCK_STREAM;
    char portstr[16];
    snprintf(portstr, sizeof portstr, "%d", port);
    int gerr = getaddrinfo(host, portstr, &hints, &ai);
    if (gerr) FAIL("resolve %s: %s", host, gai_strerror(gerr));
    fd = socket(ai->ai_family, SOCK_STREAM, 0);
    if (fd < 0 || connect(fd, ai->ai_addr, ai->ai_addrlen) < 0) {
        freeaddrinfo(ai);
        FAIL("connect %s:%d: %s", host, port, strerror(errno));
    }
    struct sockaddr_storage peer;
    socklen_t peerlen = ai->ai_addrlen <= sizeof peer ? (socklen_t)ai->ai_addrlen : (socklen_t)sizeof peer;
    memcpy(&peer, ai->ai_addr, peerlen);
    freeaddrinfo(ai);
    int one = 1;
    sw_nosigpipe_fd(fd);
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    /* (#257) Keepalive is on unless the caller turns it off. An idle link
     * that dies is found by the OS, and the next read fails instead of
     * waiting for ever. */
    {
        char kerr[256];
        if (sw_keepalive_apply(fd, &ka, kopts && kopts->tcp_keepalive_idle,
                               kopts && kopts->tcp_keepalive_interval,
                               kopts && kopts->tcp_keepalive_count, kerr, sizeof kerr)) {
            FAIL("%s", kerr);
        }
    }

    c = calloc(1, sizeof *c);
    if (!c) { close(fd); sw_sres_free(&sres); snprintf(errbuf, errlen, "out of memory"); return NULL; }
    c->fd = fd;
    c->cv_enc = cv_enc;                /* (#948) */
    c->json_enc = json_enc;            /* (#1063) */
    c->update_count = -1;
    c->drain_timeout_ms = 60000;       /* (#816) owner default: 60 s */
    c->peer = peer;                    /* (#188) the cancel socket dials this */
    c->peerlen = peerlen;
    pthread_mutex_init(&c->cancel_mu, NULL);
    {
        pthread_condattr_t ca;
        pthread_condattr_init(&ca);
#ifndef __APPLE__
        pthread_condattr_setclock(&ca, SW_CV_CLOCK);
#endif
        pthread_cond_init(&c->cancel_cv, &ca);
        pthread_condattr_destroy(&ca);
    }
    if (local_data_dir) {
        /* Own the string: the caller's opts struct is often stack memory that
         * is gone by the time an external-table statement runs. */
        c->local_data_dir = strdup(local_data_dir);
        if (!c->local_data_dir) FAIL("out of memory");
    }

    /* 1. version negotiation: propose 6, walk down on 'M' + ASCII digit */
    unsigned char v2[2];
    int version = 6, hs_version = 0;
    put_i16(v2, (unsigned)version);
    if (send_hs(c, HSV2_CLIENT_BEGIN, v2, 2)) FAIL("%s", c->err);
    for (;;) {
        int r = read_byte(c);
        if (r == 'N') { hs_version = version; break; }
        if (r == 'M') {
            version = read_byte(c) - '0';
            put_i16(v2, (unsigned)version);
            if (send_hs(c, HSV2_CLIENT_BEGIN, v2, 2)) FAIL("%s", c->err);
        } else FAIL("version negotiation: byte 0x%02x", r);
    }

    /* 2. database (string payloads are NUL-terminated) */
    if (send_hs(c, HSV2_DB, database, strlen(database) + 1)) FAIL("%s", c->err);
    if (expect_n(c, "send_database")) FAIL("%s", c->err);

    /* 3. secure session: 'S' = TLS (send SSL_CONNECT then upgrade in place);
     * 'N' = proceed in the clear. */
    unsigned char lvl[4];
    put_i32(lvl, (uint32_t)security_level);
    if (send_hs(c, HSV2_SSL_NEGOTIATE, lvl, 4)) FAIL("%s", c->err);
    int sec = read_byte(c);
    if (sec == 'S') {
#ifdef SMARTWIRE_NO_TLS
        FAIL("server requires TLS: rebuild smartwire without -DSMARTWIRE_NO_TLS");
#else
        unsigned char zero[4] = {0,0,0,0};
        if (send_hs(c, HSV2_SSL_CONNECT, zero, 4)) FAIL("%s", c->err);
        /* GH #3. Verification is OPT-IN, and the reason is compatibility rather
         * than preference: appliances ship SELF-SIGNED certificates, so
         * verifying by default would break every existing security_level 2/3
         * connection the moment someone upgraded the library. Security level 1
         * still accepts the RSA-1024/MD5 certificate of a stock NPS 7 rack (#179). */
        int verify_mode = tls_verify_mode(ssl_verify, ssl_root_cert);
        if (verify_mode < 0)
            FAIL("ssl_verify must be \"none\", \"ca\" or \"full\" (got \"%s\"). "
                 "Use \"ca\" with ssl_root_cert for a self-signed appliance; "
                 "\"full\" additionally checks the hostname and cannot pass "
                 "against a stock appliance certificate (CN=dashDB, no SAN).",
                 ssl_verify);
        c->ssl_ctx = SSL_CTX_new(TLS_client_method());
        if (!c->ssl_ctx) FAIL("SSL_CTX_new failed");
        /* (#179) The floor is TLS 1.2 and OpenSSL security level 1.
         * Measured 2026-12-07 on both lab appliances (NPS 7.2 and 11.2):
         * both negotiate TLS 1.2, both REFUSE TLS 1.0 and 1.1, and both
         * connect at security level 1 and 2. Level 0 and TLS 1.0 were set
         * for an old 7.2 rack that offered nothing better; that rack had no
         * enable_tls_v12 in postgresql.conf (TLS-CERTIFICATES.md section 5
         * gives the fix on the server side).
         *
         * Level 1 still accepts the stock NPS 7.x certificate (RSA 1024 with
         * an MD5 signature), with ssl_verify "none" and with the certificate
         * pinned ("ca"); tls_floor_test proves both. It refuses RSA keys
         * below 1024 bits, suites below 80 bits and the anonymous (aNULL)
         * suites. None of these choices changes VERIFICATION: ssl_verify
         * still decides whether the certificate is checked. */
        SSL_CTX_set_security_level(c->ssl_ctx, 1);
        SSL_CTX_set_min_proto_version(c->ssl_ctx, TLS1_2_VERSION);
        /* @SECLEVEL=1 in the cipher string as well: on distributions whose
         * default cipher list has a level baked in, set_security_level()
         * alone does not decide the level. */
        /* (#40) "ALL" alone includes the anonymous (aNULL) suites. An
         * anonymous suite sends no Certificate message, so SSL_VERIFY_PEER has
         * nothing to reject and ssl_verify was silently bypassed. The cipher
         * list therefore excludes aNULL whenever verification is requested;
         * !eNULL keeps encryption mandatory in every mode. */
        SSL_CTX_set_cipher_list(c->ssl_ctx, verify_mode == TLS_VERIFY_NONE
                                ? "ALL:!eNULL:@SECLEVEL=1"
                                : "ALL:!aNULL:!eNULL:@SECLEVEL=1");
        if (verify_mode == TLS_VERIFY_NONE) {
            SSL_CTX_set_verify(c->ssl_ctx, SSL_VERIFY_NONE, NULL);
            warn_unverified_tls_once();
        } else {
            SSL_CTX_set_verify(c->ssl_ctx, SSL_VERIFY_PEER, NULL);
            if (ssl_root_cert) {
                /* Pin the appliance's own certificate (or its CA). The system
                 * trust store will never contain a self-signed appliance cert,
                 * so this is the workable path -- and pinning the leaf defeats
                 * an active MITM regardless of the hostname check. */
                if (SSL_CTX_load_verify_locations(c->ssl_ctx, ssl_root_cert, NULL) != 1)
                    FAIL("ssl_root_cert=\"%s\" could not be loaded as a PEM "
                         "certificate (check the path is readable and the file "
                         "holds a PEM-encoded X.509 certificate)", ssl_root_cert);
                /* Treat whatever was pinned as a trust ANCHOR in its own right.
                 * Without this, pinning only works if the pinned certificate is
                 * self-signed -- and appliance certificates are not: measured
                 * live, the leaf is CN=PSPL ISSUED BY CN=NTZA, and the
                 * appliance sends the leaf alone with no intermediate. Default
                 * OpenSSL chain building then walks up looking for CN=NTZA,
                 * cannot find it, and fails with "unable to get local issuer
                 * certificate" even though the exact certificate the appliance
                 * presented is sitting in the trust store. PARTIAL_CHAIN stops
                 * the walk at any trusted certificate, which is what pinning
                 * means and what the JDBC driver gets implicitly from adding
                 * the certificate to a KeyStore as a trust entry. It also keeps
                 * the option working for a site that pins a real CA instead. */
                X509_VERIFY_PARAM *cp = SSL_CTX_get0_param(c->ssl_ctx);
                X509_VERIFY_PARAM_set_flags(cp, X509_V_FLAG_PARTIAL_CHAIN);
            } else if (SSL_CTX_set_default_verify_paths(c->ssl_ctx) != 1) {
                FAIL("ssl_verify=\"%s\" was requested with no ssl_root_cert and "
                     "the system trust store could not be loaded", ssl_verify);
            }
        }
        c->ssl = SSL_new(c->ssl_ctx);
        if (!c->ssl) FAIL("SSL_new failed");
        SSL_set_tlsext_host_name(c->ssl, host);          /* SNI, harmless */
        if (verify_mode == TLS_VERIFY_FULL) {
            /* Chain validation alone still accepts a certificate issued for a
             * DIFFERENT host, so "full" adds the name check. Not the default:
             * a stock appliance certificate can never satisfy it. */
            X509_VERIFY_PARAM *vp = SSL_get0_param(c->ssl);
            X509_VERIFY_PARAM_set_hostflags(vp, X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS);
            /* An IP address must be checked against the certificate's iPAddress
             * SAN, which is a DIFFERENT call: set1_host() only ever compares DNS
             * names, so dialling by IP against a certificate that legitimately
             * carries "IP Address:x.x.x.x" was refused as a hostname mismatch.
             * Found live once an appliance had a certificate with real SANs --
             * the previous code could not be caught by any appliance whose
             * certificate had no SAN at all. */
            int is_ip = X509_VERIFY_PARAM_set1_ip_asc(vp, host) == 1;
            if (!is_ip && X509_VERIFY_PARAM_set1_host(vp, host, 0) != 1)
                FAIL("could not set the expected certificate hostname \"%s\"", host);
        }
        if (!sw_ssl_bind_fd(c->ssl, fd)) FAIL("could not attach the TLS session to the socket");
        int sslc;
        SW_SIGPIPE_BEGIN
        sslc = SSL_connect(c->ssl);
        SW_SIGPIPE_END
        if (sslc != 1) {
            long vr = SSL_get_verify_result(c->ssl);
            /* Only a REAL verify error is a certificate problem. A handshake
             * that failed for another reason (no shared cipher, protocol
             * version, an alert) leaves vr at X509_V_OK, and reporting that as
             * "certificate verification failed: ok" hid the real cause. */
            if (verify_mode != TLS_VERIFY_NONE && vr != X509_V_OK) {
                /* The bare OpenSSL reason ("self signed certificate") sends
                 * people hunting the wrong thing on an appliance. */
                FAIL("TLS certificate verification failed for %s "
                     "(ssl_verify=\"%s\"): %s. Appliances ship SELF-SIGNED "
                     "certificates that no system trust store contains -- pass "
                     "ssl_root_cert pointing at the appliance certificate "
                     "(copy it from <data-dir>/security/server-cert.pem). If "
                     "this reports a hostname mismatch, note that stock "
                     "appliance certificates use CN=dashDB with no "
                     "subjectAltName, so ssl_verify=\"full\" cannot pass "
                     "against one: use \"ca\" with the certificate pinned, "
                     "which still defeats an active man-in-the-middle.",
                     host, ssl_verify ? ssl_verify : "none",
                     X509_verify_cert_error_string(vr));
            }
            /* Never report just "handshake failed": OpenSSL already knows WHY,
             * and throwing that away is what turns a five-minute fix into an
             * afternoon. The queue carries the real reason (protocol version,
             * cipher/DH strength, alert from the server, ...). */
            {
                unsigned long ec = ERR_peek_last_error();
                char ebuf[256] = "";
                if (ec) ERR_error_string_n(ec, ebuf, sizeof ebuf);
                /* (#179) The fix comes FIRST and the text stays short, so a
                 * caller's 256-byte errbuf still holds it. A protocol-version
                 * failure (by reason code, or by text for a reason this
                 * OpenSSL names differently) means the server offers nothing
                 * from TLS 1.2 up. */
                int reason = ec ? ERR_GET_REASON(ec) : 0;
                /* (#179 review) "wrong version number" and "record layer
                 * failure" mean that the server sent non-TLS bytes after 'S'
                 * (a cleartext error frame, a proxy, the wrong port), not an
                 * old TLS version: enable_tls_v12 does not fix that. The
                 * same split as the other drivers. Checked FIRST. */
                int not_tls = reason == SSL_R_WRONG_VERSION_NUMBER
                    || reason == SSL_R_WRONG_SSL_VERSION
                    || reason == SSL_R_PACKET_LENGTH_TOO_LONG
                    || reason == SSL_R_HTTP_REQUEST
#ifdef SSL_R_RECORD_LAYER_FAILURE
                    || reason == SSL_R_RECORD_LAYER_FAILURE
#endif
                    || strstr(ebuf, "wrong version number")
                    || strstr(ebuf, "record layer failure")
                    || strstr(ebuf, "packet length too long")
                    || strstr(ebuf, "http request");
                int proto_err = !not_tls && (reason == SSL_R_UNSUPPORTED_PROTOCOL
                    || reason == SSL_R_TLSV1_ALERT_PROTOCOL_VERSION
                    || reason == SSL_R_NO_PROTOCOLS_AVAILABLE
                    || reason == SSL_R_VERSION_TOO_LOW
                    || strstr(ebuf, "unsupported protocol")
                    || strstr(ebuf, "protocol version")
                    || strstr(ebuf, "no protocols available")
                    || strstr(ebuf, "version too low"));
                if (not_tls)
                    FAIL("TLS handshake failed: the server answered with non-TLS "
                         "bytes after accepting TLS; check the host and port "
                         "(%s:%d). OpenSSL: %s", host, port, ebuf);
                if (proto_err)
                    FAIL("TLS handshake failed: the server offers no TLS 1.2 "
                         "(NPS 7.x: set enable_tls_v12 = true in postgresql.conf "
                         "and restart; see TLS-CERTIFICATES.md). OpenSSL: %s",
                         ebuf);
                FAIL("TLS handshake failed with %s. OpenSSL: %s",
                     host, ec ? ebuf : "(no detail)");
            }
        }
        /* (#40) Defence in depth behind the cipher list: with verification
         * requested, a handshake that succeeded must also have produced a
         * peer certificate that verified. */
        if (verify_mode != TLS_VERIFY_NONE && tls_require_peer_cert(c))
            FAIL("%s", c->err);
        /* (#134) Forward secrecy, checked HERE: after the handshake and
         * before step 4 sends the user name and step 5 the password or the
         * Kerberos token. A refusal closes the socket with nothing sent. */
        if (!tls_session_forward_secret(c->ssl)) {
            if (flags & SMARTWIRE_REQUIRE_FORWARD_SECRECY)
                FAIL("TLS session has no forward secrecy (protocol %s, cipher "
                     "%s); require_forward_secrecy refuses it. No authentication "
                     "message was sent.",
                     SSL_get_version(c->ssl), SSL_get_cipher_name(c->ssl));
            warn_no_forward_secrecy(c->ssl);
        }
#endif
    } else if (sec == 'N') {
        /* The answer byte arrives in CLEARTEXT, before any TLS exists, so an
         * on-path attacker can flip 'S' to 'N' and strip the encryption the
         * caller demanded. security_level 3 means "only secured session",
         * and a certificate check (ssl_verify other than "none", or an
         * ssl_root_cert) is equally a demand for TLS: accepting 'N' under
         * either silently voided the guarantee the option makes (#39).
         * Fail closed. */
        int verify_set = ssl_verify && *ssl_verify && strcmp(ssl_verify, "none") != 0;
        const char *why = security_level >= 3 ? "security_level 3"
                        : verify_set ? "ssl_verify"
                        : ssl_root_cert ? "ssl_root_cert" : NULL;
        if (why)
            FAIL("server (or an on-path attacker) refused TLS ('N') but %s "
                 "requires a secured session; refusing to continue in "
                 "cleartext%s", why,
                 (security_level < 2 && strcmp(why, "security_level 3"))
                 ? " (security_level 0 or 1 never asks for TLS; use 2 or 3)" : "");
        /* (#134 amendment) the same for require_forward_secrecy, before
         * the USER message */
        if (flags & SMARTWIRE_REQUIRE_FORWARD_SECRECY) FAIL("%s", SW_FS_NEEDS_TLS);
    } else {
        FAIL("secure_session: byte 0x%02x (security_level %d)", sec, security_level);
    }

    /* 4. HSV2 handshake */
    if (send_hs(c, HSV2_USER, user, strlen(user) + 1)) FAIL("%s", c->err);
    if (expect_n(c, "USER")) FAIL("%s", c->err);
    unsigned char proto[4];
    put_i16(proto, 3); put_i16(proto + 2, 5);
    if (send_hs(c, HSV2_PROTOCOL, proto, 4)) FAIL("%s", c->err);
    if (expect_n(c, "PROTOCOL")) FAIL("%s", c->err);
    unsigned char pid[4];
    put_i32(pid, (uint32_t)getpid());
    if (send_hs(c, HSV2_REMOTE_PID, pid, 4)) FAIL("%s", c->err);
    if (expect_n(c, "REMOTE_PID")) FAIL("%s", c->err);
    unsigned char ct[2];
    put_i16(ct, CLIENT_TYPE_ODBC);
    if (send_hs(c, HSV2_CLIENT_TYPE, ct, 2)) FAIL("%s", c->err);
    if (expect_n(c, "CLIENT_TYPE")) FAIL("%s", c->err);
    if (hs_version == CP_VERSION_5) {
        unsigned char v[2];
        put_i16(v, 1);
        if (send_hs(c, HSV2_64BIT_VARLENA, v, 2)) FAIL("%s", c->err);
        if (expect_n(c, "64BIT_VARLENA")) FAIL("%s", c->err);
    }
    if (send_hs(c, HSV2_CLIENT_DONE, "", 1)) FAIL("%s", c->err);  /* no ack */

    /* 5. authenticate: 'R' + int32 code; MD5/SHA-256 of salt||password,
     * base64 with trailing '=' stripped. */
    int t = read_byte(c);
    if (t == 'N') t = read_byte(c);
    if (t != 'R') { nz_report_unexpected_frame(c, "auth", 'R', t); FAIL("%s", c->err); }
    int32_t code;
    if (read_i32(c, &code)) FAIL("%s", c->err);
    /* A Kerberos-mapped user is offered code 2 or 7 (which one depends on the
     * announced CLIENT_TYPE — see the AUTH_* enum). Refuse to continue if the
     * caller did not ask for Kerberos: silently doing a GSSAPI exchange for a
     * smartwire_connect() caller who passed a password would hide the fact
     * that the password was never used. */
    if (code == AUTH_KRB5 || code == AUTH_GSS) {
        if (!use_krb5)
            /* #786: NPS sends this code also when the user name does not
             * exist, so the text must not send a mistyped name to Kerberos only. */
            FAIL("the server asks for Kerberos login for user '%s' (authentication code "
                 "%d). NPS sends this code also when the user name does not exist: check "
                 "the user name, or connect with Kerberos (smartwire_connect_kerberos())",
                 user, code);
        int kerr = code == AUTH_KRB5 ? krb_auth_sendauth(c, host)
                                     : krb_auth_gss(c, host);
        if (kerr) FAIL("%s", c->err);
    } else if (use_krb5 && code == AUTH_OK) {
        /* (#42) AUTH_OK with no Kerberos exchange at all: the "server" has
         * proved nothing, and a rogue endpoint needs no keytab to send it. */
        FAIL("Kerberos requested but the server sent AUTH_OK without any "
             "Kerberos exchange, so it did not prove its identity; refusing "
             "the connection");
    } else if (use_krb5) {
        /* Asked for Kerberos, offered a password code: there is no ticket-based
         * path here at all, so say so instead of prompting for a password we
         * were never given. */
        FAIL("Kerberos requested but the server offered password auth code %d for "
             "user '%s' — this user is not Kerberos-mapped on this appliance", code, user);
    } else if (!password && (code == AUTH_PASSWORD || code == AUTH_MD5 || code == AUTH_SHA256)) {
        /* (#275) A NULL password is an error, never a crash. */
        FAIL("the server asks for a password (auth code %d) for user '%s', but "
             "the password is NULL", code, user);
    } else if (code == AUTH_PASSWORD) {
        if (send_msg(c, password, strlen(password) + 1)) FAIL("%s", c->err);
    } else if (code == AUTH_MD5 || code == AUTH_SHA256) {
        unsigned char salt[2], digest[32];
        if (read_n(c, salt, 2)) FAIL("%s", c->err);
        size_t plen = strlen(password);
        unsigned char *input = malloc(plen + 2);
        memcpy(input, salt, 2);
        memcpy(input + 2, password, plen);
        size_t dlen = code == AUTH_MD5 ? 16 : 32;
        if (code == AUTH_MD5) nz_md5(input, plen + 2, digest);
        else nz_sha256(input, plen + 2, digest);
        free(input);
        char b64[64];
        nz_b64(digest, dlen, b64);
        char *eq = strchr(b64, '=');
        if (eq) *eq = 0;                               /* strip '=' padding */
        if (send_msg(c, b64, strlen(b64) + 1)) FAIL("%s", c->err);
    } else if (code != AUTH_OK) {
        FAIL("unsupported auth code %d", code);
    }
    /* consume the auth response stream up to ReadyForQuery */
    for (;;) {
        int r = read_byte(c);
        if (r < 0) FAIL("%s", c->err);
        unsigned char skip[8];
        if (r != 'R' && r != 'N' && r != 'E' && read_n(c, skip, 8)) FAIL("%s", c->err);
        if (r == 'R') { if (read_n(c, skip, 4)) FAIL("%s", c->err); }
        else if (r == 'K') {
            /* (#188) BackendKeyData: int32 pid, int32 key. The cancel request
             * needs both. The key is a credential: it is never logged. */
            unsigned char k[8];
            if (read_n(c, k, 8)) FAIL("%s", c->err);
            c->be_pid = (uint32_t)be32(k);
            c->be_key = (uint32_t)be32(k + 4);
            c->have_key = 1;
        }
        else if (r == 'Z') break;
        else if (r == 'E') {
            /* (#273) A wrong database name comes here in the framed form,
             * a bad password in the bare form: read both, never past the
             * frame, within one deadline. */
            char e[SW_HS_ERR_MAX + 128];
            sw_read_handshake_error(c, e, sizeof e);
            FAIL("authentication failed: %s", e);
        }
    }

    /* (#188 review) From here on the socket is non-blocking: read_n tries
     * the read first and polls only when no data is there, so a statement
     * deadline costs no extra system call per read. raw_write waits for
     * room the same way. */
    {
        int fl = fcntl(c->fd, F_GETFL, 0);
        if (fl < 0 || fcntl(c->fd, F_SETFL, fl | O_NONBLOCK) < 0)
            FAIL("fcntl O_NONBLOCK: %s", strerror(errno));
        c->nonblocking = 1;
    }

    /* 6. session bootstrap: the client version, UTF-8 for frontend-computed
     * text (dbos tuples keep the stored encoding) + ISO dates.
     * (#1024) CLIENT_VERSION goes first. NPS 11.2 refuses JSON, JSONB and
     * JSONPATH columns ("Client does not support JSON datatype") to a
     * session with no client version or one older than 11.2. NPS 7.2
     * accepts the statement. The Go and Python drivers send it too. */
    smartwire_result *r0 = smartwire_query(c, SW_CLIENT_VERSION_SQL);
    if (!r0) FAIL("session bootstrap failed: %s", c->err);
    smartwire_result_free(r0);
    smartwire_result *r1 = smartwire_query(c, "set nz_encoding to 'utf8'");
    smartwire_result *r2 = smartwire_query(c, SW_ISO_DATESTYLE);
    if (!r1 || !r2) {
        if (r1) smartwire_result_free(r1);
        if (r2) smartwire_result_free(r2);
        FAIL("session bootstrap failed: %s", c->err);
    }
    smartwire_result_free(r1);
    smartwire_result_free(r2);
    /* (#981) The session settings, after the bootstrap. The query_timeout
     * of the settings applies from the first SET on, as in the Python
     * driver; smartwire_set_query_timeout() replaces it later. */
    for (int i = 0; i < sres.npicks; i++)
        if (sres.picks[i].row->client)                   /* query_timeout, in seconds */
            c->query_timeout_ms = (int)(sres.picks[i].ival * 1000);
    {
        char serr[1024];
        if (sw_session_apply(c, &sres, serr, sizeof serr)) FAIL("%s", serr);
    }
    sw_sres_free(&sres);
    return c;
#undef FAIL
}

smartwire_conn *smartwire_connect(const char *host, int port, const char *database,
                    const char *user, const char *password,
                    int security_level, char *errbuf, size_t errlen)
{
    /* Password auth stays the default and the zero-configuration path: nothing
     * Kerberos-related is loaded or attempted for this entry point. */
    return nz_connect(host, port, database, user, password, 0,
                      security_level, NULL, NULL, NULL, 0, NULL, errbuf, errlen);
}

/* (#257) The size of smartwire_opts in 0.2.8: everything before the
 * keepalive fields. 0.2.8 is released, so a caller built against that header
 * passes a struct of exactly this size. The library must never read past
 * the size the caller states. */
#define SW_OPTS_SIZE_028 offsetof(smartwire_opts, tcp_keepalive)
#define SW_OPTS_SIZE_KA (offsetof(smartwire_opts, tcp_keepalive_count) + sizeof(int))
/* (#948) A struct that covers char_varchar_encoding. The 0.2.10 struct ends
 * with tcp_keepalive_count, and the new pointer starts at or after its end:
 * a 0.2.10 caller states a size below this, so its bytes past the end of
 * its struct are never read. */
#define SW_OPTS_SIZE_ENC (offsetof(smartwire_opts, char_varchar_encoding) + sizeof(const char *))
_Static_assert(offsetof(smartwire_opts, char_varchar_encoding) >= SW_OPTS_SIZE_KA,
               "char_varchar_encoding must start after the 0.2.10 fields");
/* (#981) A struct that covers session. A 0.2.11 caller states a size below
 * this, so the library never reads a pointer past the end of its struct. */
#define SW_OPTS_SIZE_SESSION (offsetof(smartwire_opts, session) + sizeof(const char *const *))
#define SW_OPTS_SIZE_JSON (offsetof(smartwire_opts, json_encoding) + sizeof(const char *))
_Static_assert(offsetof(smartwire_opts, json_encoding) >= offsetof(smartwire_opts, session) +
               sizeof(const char *const *), "json_encoding must come after session");
_Static_assert(offsetof(smartwire_opts, session) >= SW_OPTS_SIZE_ENC,
               "session must start after the 0.2.11 fields");

smartwire_conn *smartwire_connect_opts(const smartwire_opts *o,
                    char *errbuf, size_t errlen)
{
    return smartwire_connect_opts2(o, SW_OPTS_SIZE_028, 0, errbuf, errlen);
}

smartwire_conn *smartwire_connect_opts_flags(const smartwire_opts *o,
                    unsigned int flags, char *errbuf, size_t errlen)
{
    return smartwire_connect_opts2(o, SW_OPTS_SIZE_028, flags, errbuf, errlen);
}

smartwire_conn *smartwire_connect_opts2(const smartwire_opts *o, size_t opts_size,
                    unsigned int flags, char *errbuf, size_t errlen)
{
    if (!o) {
        if (errbuf && errlen) snprintf(errbuf, errlen, "smartwire_connect_opts: opts is NULL");
        return NULL;
    }
    /* An unknown bit is a protection this library does not have: fail
     * instead of connecting without it. */
    if (flags & ~SMARTWIRE_REQUIRE_FORWARD_SECRECY) {
        if (errbuf && errlen)
            snprintf(errbuf, errlen, "smartwire_connect_opts_flags: unknown flag "
                     "bits 0x%x (this library knows 0x%x)",
                     flags & ~SMARTWIRE_REQUIRE_FORWARD_SECRECY,
                     SMARTWIRE_REQUIRE_FORWARD_SECRECY);
        return NULL;
    }
    /* Copy only what the caller says it has; every field past that stays
     * zero, which means the default. The keepalive fields count only as a
     * group: a struct that ends inside them gets the defaults. */
    smartwire_opts v;
    memset(&v, 0, sizeof v);
    size_t n = opts_size < sizeof v ? opts_size : sizeof v;
    if (opts_size < SW_OPTS_SIZE_KA && n > offsetof(smartwire_opts, tcp_keepalive))
        n = offsetof(smartwire_opts, tcp_keepalive);
    if (opts_size < SW_OPTS_SIZE_ENC && n > offsetof(smartwire_opts, char_varchar_encoding))
        n = offsetof(smartwire_opts, char_varchar_encoding);    /* (#948) */
    if (opts_size < SW_OPTS_SIZE_SESSION && n > offsetof(smartwire_opts, session))
        n = offsetof(smartwire_opts, session);                  /* (#981) */
    if (opts_size < SW_OPTS_SIZE_JSON && n > offsetof(smartwire_opts, json_encoding))
        n = offsetof(smartwire_opts, json_encoding);            /* (#1063) */
    memcpy(&v, o, n);
    /* kerberos = 1 ignores password by contract, so pass NULL rather than
     * whatever happened to be in the struct. */
    return nz_connect(v.host, v.port, v.database, v.user,
                      v.kerberos ? NULL : v.password, v.kerberos,
                      v.security_level, v.ssl_verify, v.ssl_root_cert,
                      v.local_data_dir, flags, &v, errbuf, errlen);
}

smartwire_conn *smartwire_connect_kerberos(const char *host, int port, const char *database,
                    const char *user, int security_level, char *errbuf, size_t errlen)
{
    /* host doubles as the SPN's host component (netezza/<host>@<REALM>), so it
     * must be the appliance FQDN as it appears in the appliance's own keytab —
     * an IP address or short name yields "Server not found in Kerberos
     * database" from the KDC, which krb_fail explains. */
    return nz_connect(host, port, database, user, NULL, 1,
                      security_level, NULL, NULL, NULL, 0, NULL, errbuf, errlen);
}

void smartwire_close(smartwire_conn *c)
{
    if (!c) return;
    /* (#153 review) From a notice callback the running call still uses c,
     * and the caller still holds it. So close the socket and mark the
     * connection closed, but do NOT free: smartwire_error() stays readable
     * and every later call fails with "connection closed". The callbacks run
     * after the read to 'Z', so no query is in flight on the socket. The
     * caller's own smartwire_close() frees the handle. */
    if (c->busy) {
        if (c->fd >= 0) close(c->fd);
        c->fd = -1;
        c->closed = 1;
        c->in_tx = 0;                  /* the server rolls back an open one */
        c->tx_failed = 0;
        return;
    }
    /* (#188 review) A smartwire_cancel() in another thread may still use
     * the cancel lock and the peer address: wait until it has finished
     * (bounded by its 5 s deadline) before the mutex and the handle go.
     * Closing while another thread is INSIDE a call on c is not allowed (the
     * header says so): to stop that call, use smartwire_cancel(), and close
     * after the call has returned. */
    /* (#816) An open stream: read the rest of its answer (or cancel, then
     * read) before the socket closes. NPS 7.2 restarts when a client closes
     * its socket under a running statement (#188). The caller still frees
     * the stream with smartwire_stream_close(). */
    if (c->stream) {
        smartwire_stream *s = c->stream;
        (void)sw_stream_drain(s);
        /* The caller did not read to the end: the rows that were drained
         * are lost. That must never read as a complete result, so the
         * stream fails. */
        s->rc = -1;
        snprintf(s->err, sizeof s->err, "%s", SW_STREAM_CLOSED);
        s->c = NULL;
    }
    pthread_mutex_lock(&c->cancel_mu);
    sw_cv_wait_ms(c, sw_has_inflight, sw_cancel_io_ms + 1000);
    /* (#1065) End the watcher of held cancels before the lock goes. No
     * statement runs here, so it holds nothing. */
    int join_watcher = c->watcher_on;
    c->watcher_stop = 1;
    pthread_cond_broadcast(&c->cancel_cv);
    pthread_mutex_unlock(&c->cancel_mu);
    if (join_watcher) pthread_join(c->watcher, NULL);
    /* (#264) A connection marked broken whose socket is still open may have
     * a statement in flight: cancel it before the close (NPS 7.2 restarts
     * on a close under a running query). The library now closes such a
     * socket itself after a cancel; this guard keeps the rule for every
     * other path that marks a connection broken. */
    if (c->closed && c->fd >= 0 && c->have_key) {
        char why[256];
        (void)sw_cancel_request(c, why, sizeof why);
    }
#ifndef SMARTWIRE_NO_TLS
    if (c->ssl) SSL_free(c->ssl);
    if (c->ssl_ctx) SSL_CTX_free(c->ssl_ctx);
#endif
    if (c->fd >= 0) close(c->fd);
    dbos_free(&c->dbos);
    results_clear(c);                                   /* (#153) */
    notices_clear(c);
    ext_unl_forget(c);
    free(c->guard_file);
    free(c->guard_dir);
    free(c->local_data_dir);
    free(c->srv_err);                                   /* (#817) */
    pthread_cond_destroy(&c->cancel_cv);
    pthread_mutex_destroy(&c->cancel_mu);
    free(c);
}

char *smartwire_tls_peer_cert_pem(smartwire_conn *c)
{
#ifdef SMARTWIRE_NO_TLS
    (void)c;
    return NULL;
#else
    if (!c || !c->ssl) return NULL;            /* not a TLS session */
    X509 *cert = SSL_get1_peer_certificate(c->ssl);
    if (!cert) return NULL;
    char *out = NULL;
    BIO *bio = BIO_new(BIO_s_mem());
    if (bio && PEM_write_bio_X509(bio, cert)) {
        char *data = NULL;
        long n = BIO_get_mem_data(bio, &data);
        if (n > 0 && (out = malloc((size_t)n + 1))) {
            memcpy(out, data, (size_t)n);
            out[n] = 0;
        }
    }
    if (bio) BIO_free(bio);
    X509_free(cert);
    return out;
#endif
}

const char *smartwire_tls_protocol(const smartwire_conn *c)
{
#ifdef SMARTWIRE_NO_TLS
    (void)c;
    return NULL;
#else
    return c && c->ssl ? SSL_get_version(c->ssl) : NULL;
#endif
}

const char *smartwire_tls_cipher(const smartwire_conn *c)
{
#ifdef SMARTWIRE_NO_TLS
    (void)c;
    return NULL;
#else
    return c && c->ssl ? SSL_get_cipher_name(c->ssl) : NULL;
#endif
}

int smartwire_tls_forward_secret(const smartwire_conn *c)
{
#ifdef SMARTWIRE_NO_TLS
    (void)c;
    return -1;
#else
    return c && c->ssl ? tls_session_forward_secret(c->ssl) : -1;
#endif
}

void smartwire_free_string(char *s) { free(s); }

void smartwire_set_drain_timeout(smartwire_conn *c, int timeout_ms)
{
    if (c) c->drain_timeout_ms = timeout_ms > 0 ? timeout_ms : 0;
}

void smartwire_set_query_timeout(smartwire_conn *c, int timeout_ms)
{
    if (c) c->query_timeout_ms = timeout_ms > 0 ? timeout_ms : 0;
}

int smartwire_cancel(smartwire_conn *c, char *errbuf, size_t errlen)
{
    char dummy[8];
    if (!errbuf || !errlen) { errbuf = dummy; errlen = sizeof dummy; }
    errbuf[0] = 0;
    if (!c) { snprintf(errbuf, errlen, "smartwire_cancel: connection is NULL"); return -1; }
    /* Nothing runs: send nothing, so a cancel can never reach a LATER
     * statement. (A statement that starts in the next microseconds is not
     * cancelled; call again.) (#1065) The same holds after the reader has
     * read the 'Z': the statement is complete. */
    pthread_mutex_lock(&c->cancel_mu);
    if (!c->stmt_no || c->stmt_answered) { pthread_mutex_unlock(&c->cancel_mu); return 1; }
    if (c->held) { pthread_mutex_unlock(&c->cancel_mu); return 0; }   /* one hold is enough */
    /* (#1065, session-settings 9.10.1) Send at once only when the server
     * cannot have sent the complete answer already: the reader waits on
     * the server, a load sends its file, or a cancel of this statement
     * went out before. Else hold the cancel: the reader sends it when it
     * finds no byte, and the watcher sends it at the wall-clock bound.
     * Without a cancel key nothing can be held: the send reports that. */
    if (c->have_key && !c->sock_waiting && !c->ext_loading && !c->sent_count &&
        sw_hold_locked(c, 0) == 0) {
        pthread_mutex_unlock(&c->cancel_mu);
        return 0;
    }
    int rc = sw_cancel_send_locked(c, 0, errbuf, errlen);
    pthread_mutex_unlock(&c->cancel_mu);
    return rc ? -1 : 0;
}

int smartwire_cancel_signal(smartwire_conn *c)
{
    if (!c) return -1;
    atomic_store(&c->cancel_req, 1);
    return 0;
}

/* ---- catalog API and DDL reconstruction (#948 part 4) -------------------------
 *
 * Every catalog query and every DDL rule is DATA: the rows of the shared
 * file smartwire-drivers/catalog-queries.json, copied below byte for byte
 * (`make check` fails when the copy is stale). This code holds no catalog
 * SQL. It is a port of the reference reader packaging/catalog_queries.py:
 * pick the first active row of a key, in rule_order, whose version range
 * holds the server version; fill {FROM}, {FROM:_v_x} and {IDENT:name} with
 * quoted identifiers; bind each :name through the '?' API of the library
 * (smartwire_query_params), so a value is always a quoted literal. */
/* BEGIN GENERATED catalog queries (tools/gen_catalog_queries.py) */
static const char sw_catalog_queries_json[] =
    "{\012"
    "  \"_about\": \"Catalog queries and DDL rules that the SmartWire drivers share (#943). Rows are data: add or change a row, not code. A reader picks, for a key, the first row in rule_order with is_active=true whose version range holds the server version; min_nps and max_nps compare on as many numbers as they have, so max_nps '7.2' holds 7.2.1.11 and null means no limit. SQL placeholders: :name is a bound value of the 'params' list (a driver binds it in its own style); {FROM} is the 'view' of the row and {FROM:_v_x} names another view, each as \\\"<database>\\\"..view when the database parameter is set; {IDENT:name} is the parameter as a quoted identifier. Param kinds: 'value' (exact, as NPS stores the name: unquoted names are upper case), 'like' (a LIKE pattern, default '%'), 'int', 'identifier'. 'columns' lists the result columns in order. 'xdb_view' is the cross-database form of 'view' (one query for all databases) when it exists; NPS refuses it to a user without the right ('Permission denied'), so a reader falls back to the view of each database. Each driver ships a byte-equal copy of this file; the gate packaging/tests/test_catalog_queries_943.py fails when a copy differs. packaging/catalog_queries.py is the reference reader and validator.\",\012"
    "  \"version\": 1,\012"
    "  \"parameter_contract\": {\012"
    "    \"_about\": \"How a driver passes parameters. Read it as data; a driver must not guess.\",\012"
    "    \"identifier_case\": \"stored\",\012"
    "    \"identifier_case_about\": \"This is the rule of a query row (a generic query call): a 'value' or 'identifier' parameter is the name exactly as NPS stores it. The named functions of a driver (a list, columns, keys, ddl, export_ddl) fold a plain name first: see identifier_folds. An unquoted name is stored in upper case on an UPPERCASE system, a quoted name keeps its case, spaces and hyphens. A generic query call must not fold the case and must not add quotes: the reader quotes an 'identifier' itself and binds a 'value' as text. An empty identifier is an error. NPS refuses a double quote inside a name (\\\"invalid character\\\", live 7.2 and 11.2); the reader still doubles one.\",\012"
    "    \"null_means_default\": true,\012"
    "    \"null_means_default_about\": \"A parameter that is absent or NULL takes its 'default' (for a 'like' pattern '%', which matches every name). A required parameter with no value is an error, never a NULL bind.\",\012"
    "    \"like_escape\": \"\\\\\",\012"
    "    \"like_escape_about\": \"NPS LIKE takes backslash as the escape character with no ESCAPE clause (live 7.2 and 11.2). To match a name that holds '_' or '%' as such, put a backslash before each '_', '%' and backslash: I943\\\\_T matches I943_T and not I943XT.\",\012"
    "    \"empty_means\": [\012"
    "      \"not_found\",\012"
    "      \"empty\"\012"
    "    ],\012"
    "    \"empty_means_about\": \"Per query: 'not_found' means no row is an error (no such object); 'empty' means no row is a valid answer (no keys, RANDOM distribution).\",\012"
    "    \"xdb_view_about\": \"Only a query with no 'value' parameter may have an xdb_view. An exact lookup reads the view of one database: the _xdb view would give the rows of every database with the same schema and name.\"\012"
    "  },\012"
    "  \"identifier_folds\": {\012"
    "    \"_about\": \"How a driver reads a name that its caller gives to a named catalog function (a list function, columns, keys, external_table, ddl, ddl_statements and export_ddl). Run the query 'query' once for each connection and read its column 'identifier_case'. Take the first active row of 'rows' in rule_order with that identifier_case; none is an error, never a guess. A plain name folds with the 'fold' of the row: 'upper' on an UPPERCASE system, 'lower' on a LOWERCASE system. The fold works on each character on its own and keeps a character that has no single-character form (NPS stores icx_stra\303\237e as ICX_STRA\303\237E, and a language fold of the whole text would give ICX_STRASSE). A name in double quotes keeps its exact case: the quotes go away and a doubled quote inside is one quote. A name that starts with a double quote must end with one and hold no lone double quote inside (a doubled quote is one quote, and a single quote is a normal character); else it is an error. This holds for each parameter in 'name_params' and, for a LIKE pattern, in 'pattern_params'; a plain pattern folds and a quoted pattern keeps its case. Any other parameter (a number, an object type, the arguments of a procedure) is not changed. A generic query call (query) does not fold: it takes the name as NPS stores it. The bulk load uses this section too.\",\012"
    "    \"query\": \"identifier_case\",\012"
    "    \"name_params\": [\012"
    "      \"database\",\012"
    "      \"schema\",\012"
    "      \"relation\",\012"
    "      \"view\",\012"
    "      \"procedure\",\012"
    "      \"synonym\",\012"
    "      \"sequence\"\012"
    "    ],\012"
    "    \"pattern_params\": [\012"
    "      \"aggregate_pattern\",\012"
    "      \"database_pattern\",\012"
    "      \"function_pattern\",\012"
    "      \"group_pattern\",\012"
    "      \"object_pattern\",\012"
    "      \"procedure_pattern\",\012"
    "      \"schema_pattern\",\012"
    "      \"sequence_pattern\",\012"
    "      \"synonym_pattern\",\012"
    "      \"table_pattern\",\012"
    "      \"user_pattern\",\012"
    "      \"view_pattern\"\012"
    "    ],\012"
    "    \"rows\": [\012"
    "      {\012"
    "        \"rule_order\": 10,\012"
    "        \"is_active\": true,\012"
    "        \"status\": \"enabled\",\012"
    "        \"identifier_case\": \"UPPERCASE\",\012"
    "        \"fold\": \"upper\",\012"
    "        \"source\": \"live run 2026-12-13 on NPS 7.2.1.11-P2 and 11.2.1.10: identifier_case is UPPERCASE\",\012"
    "        \"first_seen\": \"2026-12-13\",\012"
    "        \"last_confirmed\": \"2026-12-13\",\012"
    "        \"reason_excluded\": null,\012"
    "        \"notes\": \"An unquoted name is stored in upper case.\"\012"
    "      },\012"
    "      {\012"
    "        \"rule_order\": 20,\012"
    "        \"is_active\": true,\012"
    "        \"status\": \"enabled\",\012"
    "        \"identifier_case\": \"LOWERCASE\",\012"
    "        \"fold\": \"lower\",\012"
    "        \"source\": \"the SQL rule for a system with lower case identifiers; no lab appliance has it\",\012"
    "        \"first_seen\": \"2026-12-13\",\012"
    "        \"last_confirmed\": null,\012"
    "        \"reason_excluded\": null,\012"
    "        \"notes\": \"Not seen live: only a scripted server tests this row.\"\012"
    "      }\012"
    "    ]\012"
    "  },\012"
    "  \"queries\": [\012"
    "    {\012"
    "      \"key\": \"nps_version\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": null,\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"not_found\",\012"
    "      \"sql\": \"SELECT version() AS version\",\012"
    "      \"params\": [],\012"
    "      \"columns\": [\012"
    "        \"version\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"sqlalchemy _get_server_version_info\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"Gives 'Release 7.2.1.11-P2 [Build 7]' or 'Release 11.2.1.10 [Build 300]'. A reader takes the numbers after 'Release' and compares them with min_nps and max_nps.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"databases\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": null,\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, owner, objid, defschema, encoding FROM _v_database WHERE database LIKE :database_pattern ORDER BY database\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"owner\",\012"
    "        \"objid\",\012"
    "        \"defschema\",\012"
    "        \"encoding\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"jdbc getCatalogs\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"_v_database is global: it has no per-database or _xdb form.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"schemas\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_schema\",\012"
    "      \"xdb_view\": \"_v_schema_xdb\",\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, owner, schemaid FROM {FROM} WHERE schema LIKE :schema_pattern AND schemaid > :min_schemaid ORDER BY database, schema\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"min_schemaid\",\012"
    "          \"kind\": \"int\",\012"
    "          \"required\": false,\012"
    "          \"default\": 200000\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"owner\",\012"
    "        \"schemaid\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"jdbc getSchemas\",\012"
    "        \"sqlalchemy get_schema_names\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"min_schemaid (default 200000, as SQLAlchemy uses) hides the system schemas such as DEFINITION_SCHEMA and INFORMATION_SCHEMA; min_schemaid=0 lists them. The lab test database had no schema below 200000. The lab users get 'Permission denied' on the _xdb view.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"tables\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_table\",\012"
    "      \"xdb_view\": \"_v_table_xdb\",\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, tablename, objtype, owner, description, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND tablename LIKE :table_pattern AND objtype LIKE :objtype_pattern AND objid > :min_objid ORDER BY database, schema, tablename\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"table_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"objtype_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"min_objid\",\012"
    "          \"kind\": \"int\",\012"
    "          \"required\": false,\012"
    "          \"default\": 200000\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"tablename\",\012"
    "        \"objtype\",\012"
    "        \"owner\",\012"
    "        \"description\",\012"
    "        \"objid\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"jdbc getTables\",\012"
    "        \"sqlalchemy get_table_names\",\012"
    "        \"pyida ida_tables (reads _v_objects)\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"OBJTYPE is 'TABLE', 'EXTERNAL TABLE' or 'TEMP TABLE'. In a LIKE pattern '_' matches any one character: use the exact key 'table' for one table.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"table\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_table\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"not_found\",\012"
    "      \"sql\": \"SELECT database, schema, tablename, objtype, owner, description, objid FROM {FROM} WHERE schema = :schema AND tablename = :relation AND objid > :min_objid\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"relation\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"min_objid\",\012"
    "          \"kind\": \"int\",\012"
    "          \"required\": false,\012"
    "          \"default\": 200000\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"tablename\",\012"
    "        \"objtype\",\012"
    "        \"owner\",\012"
    "        \"description\",\012"
    "        \"objid\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"sqlalchemy get_table_oid\",\012"
    "        \"sqlalchemy has_table\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"One table, by the names as NPS stores them (unquoted names are upper case). No row means no such table. OBJTYPE can be 'EXTERNAL TABLE' or 'TEMP TABLE': the table DDL rule refuses both.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"views\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_view\",\012"
    "      \"xdb_view\": \"_v_view_xdb\",\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, viewname, owner, description, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND viewname LIKE :view_pattern AND objid > :min_objid ORDER BY database, schema, viewname\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"view_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"min_objid\",\012"
    "          \"kind\": \"int\",\012"
    "          \"required\": false,\012"
    "          \"default\": 200000\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"viewname\",\012"
    "        \"owner\",\012"
    "        \"description\",\012"
    "        \"objid\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"jdbc getTables\",\012"
    "        \"sqlalchemy get_view_names\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"Every database also shows about 310 built-in system views (objid < 200000; 309 on 7.2, 311 on 11.2). min_objid=0 lists them too.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"view\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_view\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"not_found\",\012"
    "      \"sql\": \"SELECT database, schema, viewname, owner, description, definition, objtype FROM {FROM} WHERE schema = :schema AND viewname = :view\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"view\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"viewname\",\012"
    "        \"owner\",\012"
    "        \"description\",\012"
    "        \"definition\",\012"
    "        \"objtype\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"sqlalchemy get_view_definition\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-13\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"DEFINITION is the text that NPS keeps after it rewrites the view, with a ';' at the end, for example: SELECT T.\\\"ID\\\", T.CUST FROM ADMIN.T WHERE (T.AMT > '0'::NUMERIC); The same on 7.2 and 11.2. OBJTYPE is VIEW for a plain view; _v_view also lists MATERIALIZED VIEW, SYSTEM VIEW and MANAGEMENT VIEW rows for an ADMIN user (live 2026-12-13, NPS 11), so the DDL rule guards on it.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"columns\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_relation_column\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"not_found\",\012"
    "      \"sql\": \"SELECT database, schema, name AS relation, type AS relation_type, attnum, attname, format_type, attnotnull, coldefault, description, atttypid, attcolleng FROM {FROM} WHERE schema = :schema AND name = :relation ORDER BY attnum\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"relation\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"relation\",\012"
    "        \"relation_type\",\012"
    "        \"attnum\",\012"
    "        \"attname\",\012"
    "        \"format_type\",\012"
    "        \"attnotnull\",\012"
    "        \"coldefault\",\012"
    "        \"description\",\012"
    "        \"atttypid\",\012"
    "        \"attcolleng\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"jdbc getColumns\",\012"
    "        \"sqlalchemy get_columns\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"Works for a table, a view and a sequence (RELATION_TYPE TABLE, VIEW, SEQUENCE). FORMAT_TYPE carries the size: CHARACTER VARYING(20), NUMERIC(12,3), NATIONAL CHARACTER VARYING(30). COLDEFAULT is the catalog text: 'x'::\\\"NVARCHAR\\\" for a VARCHAR column with DEFAULT 'x', 0, NOW(). ATTNOTNULL is BOOLEAN.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"distribution_columns\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_table_dist_map\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, tablename, distseqno, attname FROM {FROM} WHERE schema = :schema AND tablename = :relation ORDER BY distseqno\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"relation\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"tablename\",\012"
    "        \"distseqno\",\012"
    "        \"attname\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"sqlalchemy get_table_options\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"No row means DISTRIBUTE ON RANDOM. DISTSEQNO keeps the order of DISTRIBUTE ON (CUST, ID).\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"organize_columns\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_table_organize_column\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT t.database, o.schema, o.tablename, o.orgseqno, o.attname FROM {FROM} o JOIN {FROM:_v_table} t ON t.objid = o.objid WHERE o.schema = :schema AND o.tablename = :relation ORDER BY o.orgseqno\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"relation\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"tablename\",\012"
    "        \"orgseqno\",\012"
    "        \"attname\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"sqlalchemy get_table_options\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"This view has no DATABASE and no OWNER column (7.2 and 11.2), so the query takes DATABASE from _v_table of the same database. No row means no ORGANIZE ON.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"primary_key\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_relation_keydata\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, relation, constraintname, conseq, attname, deferrable, deferred FROM {FROM} WHERE contype = 'p' AND schema = :schema AND relation = :relation ORDER BY conseq\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"relation\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"relation\",\012"
    "        \"constraintname\",\012"
    "        \"conseq\",\012"
    "        \"attname\",\012"
    "        \"deferrable\",\012"
    "        \"deferred\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"jdbc getPrimaryKeys\",\012"
    "        \"sqlalchemy get_pk_constraint\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"One row per key column. NPS records the key but does not enforce it. DEFERRABLE is 'NOT DEFERRABLE' and DEFERRED is 'INITIALLY IMMEDIATE' by default.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"unique_keys\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_relation_keydata\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, relation, constraintname, conseq, attname, deferrable, deferred FROM {FROM} WHERE contype = 'u' AND schema = :schema AND relation = :relation ORDER BY constraintname, conseq\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"relation\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"relation\",\012"
    "        \"constraintname\",\012"
    "        \"conseq\",\012"
    "        \"attname\",\012"
    "        \"deferrable\",\012"
    "        \"deferred\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"jdbc getIndexInfo\",\012"
    "        \"sqlalchemy get_unique_constraints\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"One row per key column, grouped by CONSTRAINTNAME.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"foreign_keys\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_relation_keydata\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, relation, constraintname, conseq, attname, pkdatabase, pkschema, pkrelation, pkattname, pkconseq, updt_type, del_type, match_type, deferrable, deferred, refconstrname FROM {FROM} WHERE contype = 'f' AND schema = :schema AND relation = :relation ORDER BY constraintname, conseq\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"relation\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"relation\",\012"
    "        \"constraintname\",\012"
    "        \"conseq\",\012"
    "        \"attname\",\012"
    "        \"pkdatabase\",\012"
    "        \"pkschema\",\012"
    "        \"pkrelation\",\012"
    "        \"pkattname\",\012"
    "        \"pkconseq\",\012"
    "        \"updt_type\",\012"
    "        \"del_type\",\012"
    "        \"match_type\",\012"
    "        \"deferrable\",\012"
    "        \"deferred\",\012"
    "        \"refconstrname\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"jdbc getImportedKeys\",\012"
    "        \"sqlalchemy get_foreign_keys\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"The keys of this table that refer to other tables. UPDT_TYPE and DEL_TYPE are 'NO ACTION', 'CASCADE' and so on. MATCH_TYPE is 'UNSPECIFIED'. REFCONSTRNAME is the referred key; it is '' (not NULL) on a primary or unique key row.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"referencing_keys\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_relation_keydata\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, relation, constraintname, conseq, attname, pkdatabase, pkschema, pkrelation, pkattname, pkconseq, updt_type, del_type, match_type, deferrable, deferred, refconstrname FROM {FROM} WHERE contype = 'f' AND pkschema = :schema AND pkrelation = :relation ORDER BY database, schema, relation, constraintname, conseq\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"relation\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"relation\",\012"
    "        \"constraintname\",\012"
    "        \"conseq\",\012"
    "        \"attname\",\012"
    "        \"pkdatabase\",\012"
    "        \"pkschema\",\012"
    "        \"pkrelation\",\012"
    "        \"pkattname\",\012"
    "        \"pkconseq\",\012"
    "        \"updt_type\",\012"
    "        \"del_type\",\012"
    "        \"match_type\",\012"
    "        \"deferrable\",\012"
    "        \"deferred\",\012"
    "        \"refconstrname\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"jdbc getExportedKeys\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"The foreign keys of other tables that refer to this table. NPS keeps a foreign key in the catalog of the database of the referring table.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"procedures\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_procedure\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, procedure, proceduresignature, arguments, numargs, returns, varargs, executedasowner, owner, description, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND procedure LIKE :procedure_pattern ORDER BY database, schema, procedure, proceduresignature\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"procedure_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"procedure\",\012"
    "        \"proceduresignature\",\012"
    "        \"arguments\",\012"
    "        \"numargs\",\012"
    "        \"returns\",\012"
    "        \"varargs\",\012"
    "        \"executedasowner\",\012"
    "        \"owner\",\012"
    "        \"description\",\012"
    "        \"objid\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"jdbc getProcedures\",\012"
    "        \"jdbc getProcedureColumns\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"_v_procedure has no _xdb form: read it in each database. ARGUMENTS is '(INTEGER, CHARACTER VARYING(20))'; a VARARGS procedure has '()' and VARARGS true. EXECUTEDASOWNER is BOOLEAN: false means EXECUTE AS CALLER.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"procedure_definition\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_procedure\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"not_found\",\012"
    "      \"sql\": \"SELECT database, schema, procedure, proceduresignature, arguments, returns, varargs, executedasowner, owner, description, proceduresource FROM {FROM} WHERE schema = :schema AND procedure = :procedure AND arguments = :arguments\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"procedure\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"arguments\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"procedure\",\012"
    "        \"proceduresignature\",\012"
    "        \"arguments\",\012"
    "        \"returns\",\012"
    "        \"varargs\",\012"
    "        \"executedasowner\",\012"
    "        \"owner\",\012"
    "        \"description\",\012"
    "        \"proceduresource\"\012"
    "      ],\012"
    "      \"used_by\": [],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"One overload, by the name and ARGUMENTS as NPS stores them: P and (INTEGER, CHARACTER VARYING(20)). Do not look it up by PROCEDURESIGNATURE: NPS keeps the name there as the CREATE wrote it, so a quoted CREATE gives \\\"P\\\"(INTEGER) and an unquoted one P(INTEGER) (live 7.2). PROCEDURESOURCE is the text between BEGIN_PROC and END_PROC, with its newlines.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"synonyms\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_synonym\",\012"
    "      \"xdb_view\": \"_v_synonym_xdb\",\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, synonym_name, refdatabase, refschema, refobjname, owner, description, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND synonym_name LIKE :synonym_pattern ORDER BY database, schema, synonym_name\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"synonym_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"synonym_name\",\012"
    "        \"refdatabase\",\012"
    "        \"refschema\",\012"
    "        \"refobjname\",\012"
    "        \"owner\",\012"
    "        \"description\",\012"
    "        \"objid\"\012"
    "      ],\012"
    "      \"used_by\": [],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"REFDATABASE, REFSCHEMA and REFOBJNAME name the object as the CREATE SYNONYM gave it.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"synonym\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_synonym\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"not_found\",\012"
    "      \"sql\": \"SELECT database, schema, synonym_name, refdatabase, refschema, refobjname, owner, description FROM {FROM} WHERE schema = :schema AND synonym_name = :synonym\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"synonym\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"synonym_name\",\012"
    "        \"refdatabase\",\012"
    "        \"refschema\",\012"
    "        \"refobjname\",\012"
    "        \"owner\",\012"
    "        \"description\"\012"
    "      ],\012"
    "      \"used_by\": [],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"sequences\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_sequence\",\012"
    "      \"xdb_view\": \"_v_sequence_xdb\",\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, seqname, owner, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND seqname LIKE :sequence_pattern AND objid > :min_objid ORDER BY database, schema, seqname\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"sequence_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"min_objid\",\012"
    "          \"kind\": \"int\",\012"
    "          \"required\": false,\012"
    "          \"default\": 200000\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"seqname\",\012"
    "        \"owner\",\012"
    "        \"objid\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"sqlalchemy has_sequence\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"_v_sequence has no START, INCREMENT or limits: see 'sequence_attributes'.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"sequence_attributes\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": null,\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"not_found\",\012"
    "      \"sql\": \"SELECT sequence_name, CASE datatype WHEN 20 THEN 'BIGINT' WHEN 23 THEN 'INTEGER' WHEN 21 THEN 'SMALLINT' WHEN 2500 THEN 'BYTEINT' END AS data_type, datatype, last_value, increment_by, min_value, max_value, is_cycled, is_called, cache_value, CASE WHEN NOT is_called THEN last_value WHEN is_cycled AND increment_by > 0 AND last_value > max_value - increment_by THEN min_value WHEN is_cycled AND increment_by < 0 AND last_value < min_value - increment_by THEN max_value ELSE last_value + increment_by END AS start_with FROM {IDENT:database}.{IDENT:schema}.{IDENT:sequence}\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"sequence\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"sequence_name\",\012"
    "        \"data_type\",\012"
    "        \"datatype\",\012"
    "        \"last_value\",\012"
    "        \"increment_by\",\012"
    "        \"min_value\",\012"
    "        \"max_value\",\012"
    "        \"is_cycled\",\012"
    "        \"is_called\",\012"
    "        \"cache_value\",\012"
    "        \"start_with\"\012"
    "      ],\012"
    "      \"used_by\": [],\012"
    "      \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "      \"first_seen\": \"2026-12-11\",\012"
    "      \"last_confirmed\": \"2026-12-11\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"A sequence reads as a one-row relation. The lab users get 'Permission denied' on _vt_sequence. DATATYPE is the type OID: 20 BIGINT, 23 INTEGER, 21 SMALLINT, 2500 BYTEINT (live, 7.2 and 11.2); another OID gives a NULL DATA_TYPE, and the sequence DDL rule refuses it. START_WITH is LAST_VALUE before the first NEXT VALUE, else the next value; NPS hands out values from a cache, so a new sequence that starts there gives no value twice. Version difference: CACHE_VALUE of a default INTEGER sequence is 10000 on 7.2 and 100000 on 11.2. CREATE SEQUENCE has no CACHE clause, so the DDL omits it.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"table_sizes\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_table_storage_stat\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT schema, tablename, objtype, owner, reldistmethod, allocated_bytes, used_bytes, skew, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND tablename LIKE :table_pattern AND objid > :min_objid ORDER BY schema, tablename\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"table_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"min_objid\",\012"
    "          \"kind\": \"int\",\012"
    "          \"required\": false,\012"
    "          \"default\": 200000\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"schema\",\012"
    "        \"tablename\",\012"
    "        \"objtype\",\012"
    "        \"owner\",\012"
    "        \"reldistmethod\",\012"
    "        \"allocated_bytes\",\012"
    "        \"used_bytes\",\012"
    "        \"skew\",\012"
    "        \"objid\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"catalog API\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)\",\012"
    "      \"first_seen\": \"2026-12-12\",\012"
    "      \"last_confirmed\": \"2026-12-12\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"The storage of each table of the database: tables and external tables (OBJTYPE 'TABLE' or 'EXTERNAL TABLE'). ALLOCATED_BYTES, USED_BYTES and SKEW are NUMERIC, and NULL for a table with no data on disk and for an external table: NULL is 'no storage', never 0. RELDISTMETHOD is a number (6004 for a table, 6005 for an external table, live). The view has no DATABASE column; \\\"DB\\\".._v_table_storage_stat gives the rows of that database (live). There is no _xdb view (live 7.2 and 11.2).\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"sessions\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_session\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT id, pid, username, dbname, type, conntime, status, command, priority, ipaddr, client_os_username FROM {FROM} WHERE COALESCE(username, '') LIKE :user_pattern AND COALESCE(dbname, '') LIKE :database_pattern ORDER BY id\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"user_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"database_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"id\",\012"
    "        \"pid\",\012"
    "        \"username\",\012"
    "        \"dbname\",\012"
    "        \"type\",\012"
    "        \"conntime\",\012"
    "        \"status\",\012"
    "        \"command\",\012"
    "        \"priority\",\012"
    "        \"ipaddr\",\012"
    "        \"client_os_username\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"catalog API\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)\",\012"
    "      \"first_seen\": \"2026-12-12\",\012"
    "      \"last_confirmed\": \"2026-12-12\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"A user without the ADMIN privilege sees only some rows; that is a valid answer, not an error. The lab user without ADMIN sees only its own sessions (live: 1 row on 7.2, 2 on 11.2, all of that user). COALESCE in the WHERE clause keeps a row with a NULL name when the pattern is '%'. IPADDR is the client address; CONNTIME is the connect time.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"running_queries\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_qrystat\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT qs_sessionid, qs_planid, qs_clientid, qs_cliipaddr, qs_sql, qs_state, qs_tsubmit, qs_tstart, qs_priority, qs_estcost, qs_snippets, qs_cursnipt, qs_resrows, qs_resbytes FROM {FROM} ORDER BY qs_tsubmit, qs_sessionid, qs_planid\",\012"
    "      \"params\": [],\012"
    "      \"columns\": [\012"
    "        \"qs_sessionid\",\012"
    "        \"qs_planid\",\012"
    "        \"qs_clientid\",\012"
    "        \"qs_cliipaddr\",\012"
    "        \"qs_sql\",\012"
    "        \"qs_state\",\012"
    "        \"qs_tsubmit\",\012"
    "        \"qs_tstart\",\012"
    "        \"qs_priority\",\012"
    "        \"qs_estcost\",\012"
    "        \"qs_snippets\",\012"
    "        \"qs_cursnipt\",\012"
    "        \"qs_resrows\",\012"
    "        \"qs_resbytes\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"catalog API\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)\",\012"
    "      \"first_seen\": \"2026-12-12\",\012"
    "      \"last_confirmed\": \"2026-12-12\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"A user without the ADMIN privilege sees only some rows; that is a valid answer, not an error. The view holds only the queries that run now; the system bounds its size. The lab user without ADMIN saw 0 rows with no other query running (live 7.2 and 11.2): an empty list is a valid answer.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"query_history\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_qryhist\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT qh_sessionid, qh_planid, qh_database, qh_user, qh_sql, qh_tsubmit, qh_tstart, qh_tend, qh_priority, qh_estcost, qh_snippets, qh_resrows, qh_resbytes, qh_client_application_name FROM {FROM} WHERE COALESCE(qh_user, '') LIKE :user_pattern AND COALESCE(qh_database, '') LIKE :database_pattern ORDER BY qh_tsubmit DESC, qh_sessionid, qh_planid\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"user_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"database_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"qh_sessionid\",\012"
    "        \"qh_planid\",\012"
    "        \"qh_database\",\012"
    "        \"qh_user\",\012"
    "        \"qh_sql\",\012"
    "        \"qh_tsubmit\",\012"
    "        \"qh_tstart\",\012"
    "        \"qh_tend\",\012"
    "        \"qh_priority\",\012"
    "        \"qh_estcost\",\012"
    "        \"qh_snippets\",\012"
    "        \"qh_resrows\",\012"
    "        \"qh_resbytes\",\012"
    "        \"qh_client_application_name\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"catalog API\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)\",\012"
    "      \"first_seen\": \"2026-12-12\",\012"
    "      \"last_confirmed\": \"2026-12-12\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"A user without the ADMIN privilege sees only some rows; that is a valid answer, not an error. The view holds only the recent queries (2000 rows on both lab systems); the system bounds its size. For a user without ADMIN, NPS gives the rows of other users with QH_USER, QH_DATABASE and QH_SQL NULL (live, the lab user without ADMIN: 2000 rows, about 1900 of them with these columns NULL). COALESCE in the WHERE clause keeps these rows when the pattern is '%'; a user or database pattern skips them. Newest first.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"users\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_user\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT username, owner, createdate, validuntil, rowlimit, acct_locked, sessiontimeout, querytimeout, def_priority, max_priority, useresourcegrpname, useauth, objid FROM {FROM} WHERE username LIKE :user_pattern ORDER BY username\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"user_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"username\",\012"
    "        \"owner\",\012"
    "        \"createdate\",\012"
    "        \"validuntil\",\012"
    "        \"rowlimit\",\012"
    "        \"acct_locked\",\012"
    "        \"sessiontimeout\",\012"
    "        \"querytimeout\",\012"
    "        \"def_priority\",\012"
    "        \"max_priority\",\012"
    "        \"useresourcegrpname\",\012"
    "        \"useauth\",\012"
    "        \"objid\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"catalog API\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)\",\012"
    "      \"first_seen\": \"2026-12-12\",\012"
    "      \"last_confirmed\": \"2026-12-12\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"A user without the ADMIN privilege sees only some rows; that is a valid answer, not an error. The lab user without ADMIN sees only its own user row (live 7.2 and 11.2). ACCT_LOCKED is BOOLEAN; USEAUTH is 'LOCAL' or the external authentication; VALIDUNTIL is NULL for no limit.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"groups\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_group\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT groupname, owner, createdate, rowlimit, sessiontimeout, querytimeout, def_priority, max_priority, grorsgpercent, rsgmaxpercent, collecthistory, concurrentsess, objid FROM {FROM} WHERE groupname LIKE :group_pattern ORDER BY groupname\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"group_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"groupname\",\012"
    "        \"owner\",\012"
    "        \"createdate\",\012"
    "        \"rowlimit\",\012"
    "        \"sessiontimeout\",\012"
    "        \"querytimeout\",\012"
    "        \"def_priority\",\012"
    "        \"max_priority\",\012"
    "        \"grorsgpercent\",\012"
    "        \"rsgmaxpercent\",\012"
    "        \"collecthistory\",\012"
    "        \"concurrentsess\",\012"
    "        \"objid\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"catalog API\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)\",\012"
    "      \"first_seen\": \"2026-12-12\",\012"
    "      \"last_confirmed\": \"2026-12-12\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"A user without the ADMIN privilege sees only some rows; that is a valid answer, not an error. The lab user without ADMIN sees no group row, not even PUBLIC (live 7.2 and 11.2), although group_members lists PUBLIC for it.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"group_members\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_groupusers\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT groupname, username FROM {FROM} WHERE groupname LIKE :group_pattern AND username LIKE :user_pattern ORDER BY groupname, username\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"group_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"user_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"groupname\",\012"
    "        \"username\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"catalog API\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)\",\012"
    "      \"first_seen\": \"2026-12-12\",\012"
    "      \"last_confirmed\": \"2026-12-12\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"A user without the ADMIN privilege sees only some rows; that is a valid answer, not an error. The lab user without ADMIN sees one row: PUBLIC and its own name (live 7.2 and 11.2).\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"functions\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_function\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, function, owner, createdate, description, returns, arguments, functionsignature, deterministic, fenced, externalname, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND function LIKE :function_pattern AND objid > :min_objid ORDER BY database, schema, function, functionsignature\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"function_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"min_objid\",\012"
    "          \"kind\": \"int\",\012"
    "          \"required\": false,\012"
    "          \"default\": 200000\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"function\",\012"
    "        \"owner\",\012"
    "        \"createdate\",\012"
    "        \"description\",\012"
    "        \"returns\",\012"
    "        \"arguments\",\012"
    "        \"functionsignature\",\012"
    "        \"deterministic\",\012"
    "        \"fenced\",\012"
    "        \"externalname\",\012"
    "        \"objid\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"catalog API\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)\",\012"
    "      \"first_seen\": \"2026-12-12\",\012"
    "      \"last_confirmed\": \"2026-12-12\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"The user-defined functions (UDX) of the database, one row for each signature. min_objid 0 lists the built-in functions too. DETERMINISTIC and FENCED are BOOLEAN; EXTERNALNAME is the entry point of the object file. There is no _xdb view (live 7.2 and 11.2).\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"aggregates\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_aggregate\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, aggregate, owner, createdate, description, returns, arguments, aggregatesignature, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND aggregate LIKE :aggregate_pattern AND objid > :min_objid ORDER BY database, schema, aggregate, aggregatesignature\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"aggregate_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"min_objid\",\012"
    "          \"kind\": \"int\",\012"
    "          \"required\": false,\012"
    "          \"default\": 200000\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"aggregate\",\012"
    "        \"owner\",\012"
    "        \"createdate\",\012"
    "        \"description\",\012"
    "        \"returns\",\012"
    "        \"arguments\",\012"
    "        \"aggregatesignature\",\012"
    "        \"objid\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"catalog API\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)\",\012"
    "      \"first_seen\": \"2026-12-12\",\012"
    "      \"last_confirmed\": \"2026-12-12\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"The user-defined aggregates (UDA) of the database, one row for each signature. min_objid 0 lists the built-in aggregates too. There is no _xdb view (live 7.2 and 11.2).\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"objects\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_objects\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT schema, objname, objtype, objclass, owner, createdate, description, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND objname LIKE :object_pattern AND objtype LIKE :objtype_pattern AND objid > :min_objid ORDER BY schema, objname, objtype\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"object_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"objtype_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"min_objid\",\012"
    "          \"kind\": \"int\",\012"
    "          \"required\": false,\012"
    "          \"default\": 200000\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"schema\",\012"
    "        \"objname\",\012"
    "        \"objtype\",\012"
    "        \"objclass\",\012"
    "        \"owner\",\012"
    "        \"createdate\",\012"
    "        \"description\",\012"
    "        \"objid\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"catalog API\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)\",\012"
    "      \"first_seen\": \"2026-12-12\",\012"
    "      \"last_confirmed\": \"2026-12-12\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"A search across the object types of the database: OBJTYPE is for example 'TABLE', 'EXTERNAL TABLE', 'VIEW', 'SEQUENCE'. _v_objects lists no synonym and no procedure (live 7.2 and 11.2): use the 'synonyms' and 'procedures' queries for them. The view has no DATABASE column; \\\"DB\\\".._v_objects gives the objects of that database (live). There is no _xdb view (live 7.2 and 11.2).\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"plain_views\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_view\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"empty\",\012"
    "      \"sql\": \"SELECT database, schema, viewname, objtype, owner, description, objid FROM {FROM} WHERE schema LIKE :schema_pattern AND viewname LIKE :view_pattern AND objtype = 'VIEW' AND objid > :min_objid ORDER BY database, schema, viewname\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"view_pattern\",\012"
    "          \"kind\": \"like\",\012"
    "          \"required\": false,\012"
    "          \"default\": \"%\"\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"min_objid\",\012"
    "          \"kind\": \"int\",\012"
    "          \"required\": false,\012"
    "          \"default\": 200000\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"viewname\",\012"
    "        \"objtype\",\012"
    "        \"owner\",\012"
    "        \"description\",\012"
    "        \"objid\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"catalog API\",\012"
    "        \"DDL export\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md sections 3 and 5)\",\012"
    "      \"first_seen\": \"2026-12-12\",\012"
    "      \"last_confirmed\": \"2026-12-12\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"The plain views of the database: OBJTYPE 'VIEW' only. _v_view also holds 'SYSTEM VIEW' and 'MANAGEMENT VIEW' rows (live 7.2 and 11.2: about 310, with objid < 200000), and this query keeps out any other OBJTYPE, so a materialized view never reaches the view DDL rule, which renders CREATE VIEW. The DDL export lists views with it. The 'views' query lists every OBJTYPE.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"external_table\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"11\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": \"_v_external\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"not_found\",\012"
    "      \"sql\": \"SELECT e.database, e.schema, e.tablename, t.description, o.extobjname AS dataobject, e.delim, e.escape, e.nullvalue, e.nullvalue IS NOT NULL AS nullvalue_given, e.quotedvalue, e.requirequotes, e.maxerrors, e.maxrows, e.skiprows, e.fillrecord, e.truncstring, e.crinstring, e.ctrlchars, e.lfinstring, e.ignorezero, e.datestyle, COALESCE(e.datedelim, '') AS datedelim, e.timestyle, COALESCE(e.timedelim, '') AS timedelim, COALESCE(e.datetimedelim, '') AS datetimedelim, COALESCE(e.meridiandelim, '') AS meridiandelim, e.decimaldelim, e.boolstyle, e.encoding, e.y2base, e.logdir, e.remotesource, e.socketbufsize, e.includezeroseconds, e.timeextrazeros, e.disablenfc, e.includeheader, e.adjustdistzeroint, CASE WHEN e.recorddelim = chr(10) THEN NULL ELSE e.recorddelim END AS recorddelim, e.recorddelim IS NOT NULL AND e.recorddelim <> chr(10) AS recorddelim_given, e.format, e.compress, CASE WHEN e.rejectfile IS NULL AND e.codeset IS NULL AND e.diststats IS NULL AND e.nullindicator IS NULL AND e.layout IS NULL AND e.logfile IS NULL AND e.badfile IS NULL AND e.recordlength IS NULL AND e.cloud_connstring IS NULL THEN 'NONE' ELSE 'SET' END AS other_options, CASE WHEN o.extobjname LIKE '%''%' THEN 'YES' ELSE 'NO' END AS dataobject_quote FROM {FROM} e JOIN {FROM:_v_extobject} o ON o.objid = e.relid JOIN {FROM:_v_table} t ON t.objid = e.relid WHERE e.schema = :schema AND e.tablename = :relation\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"relation\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"tablename\",\012"
    "        \"description\",\012"
    "        \"dataobject\",\012"
    "        \"delim\",\012"
    "        \"escape\",\012"
    "        \"nullvalue\",\012"
    "        \"nullvalue_given\",\012"
    "        \"quotedvalue\",\012"
    "        \"requirequotes\",\012"
    "        \"maxerrors\",\012"
    "        \"maxrows\",\012"
    "        \"skiprows\",\012"
    "        \"fillrecord\",\012"
    "        \"truncstring\",\012"
    "        \"crinstring\",\012"
    "        \"ctrlchars\",\012"
    "        \"lfinstring\",\012"
    "        \"ignorezero\",\012"
    "        \"datestyle\",\012"
    "        \"datedelim\",\012"
    "        \"timestyle\",\012"
    "        \"timedelim\",\012"
    "        \"datetimedelim\",\012"
    "        \"meridiandelim\",\012"
    "        \"decimaldelim\",\012"
    "        \"boolstyle\",\012"
    "        \"encoding\",\012"
    "        \"y2base\",\012"
    "        \"logdir\",\012"
    "        \"remotesource\",\012"
    "        \"socketbufsize\",\012"
    "        \"includezeroseconds\",\012"
    "        \"timeextrazeros\",\012"
    "        \"disablenfc\",\012"
    "        \"includeheader\",\012"
    "        \"adjustdistzeroint\",\012"
    "        \"recorddelim\",\012"
    "        \"recorddelim_given\",\012"
    "        \"format\",\012"
    "        \"compress\",\012"
    "        \"other_options\",\012"
    "        \"dataobject_quote\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"DDL external_table\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)\",\012"
    "      \"first_seen\": \"2026-12-12\",\012"
    "      \"last_confirmed\": \"2026-12-12\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"One external table: _v_external joined with _v_extobject (RELID = OBJID; EXTOBJNAME is the DATAOBJECT path) and _v_table (the comment). No row means no such external table. Live facts (7.2 and 11.2): NPS fills a default for an option that the CREATE does not give (DELIM '|', DATESTYLE 'YMD', NULLVALUE 'NULL', QUOTEDVALUE 'NO', BOOLSTYLE '1_0', TIMESTYLE '24HOUR', DATEDELIM '-', TIMEDELIM ':', DATETIMEDELIM ' ', MERIDIANDELIM ' ', LOGDIR '/tmp', MAXERRORS 1, SOCKETBUFSIZE 8388608, RECORDDELIM newline, FORMAT 'TEXT', COMPRESS 'FALSE', ENCODING 'INTERNAL'). A BOOLEAN option reads back true, or NULL for FALSE and for not given. REMOTESOURCE reads back upper case ('ODBC') or NULL. DELIMITER '\\\\t' and DELIMITER 9 both store a TAB character; RECORDDELIM '\\\\r\\\\n' stores the 4 characters as typed. Normalisations: DATEDELIM '', TIMEDELIM '', DATETIMEDELIM '' and MERIDIANDELIM '' read back as NULL, so COALESCE gives '' (NULL here means 'empty', not 'default'); NULLVALUE '' and RECORDDELIM '' read back as '', so the rule tests NULLVALUE_GIVEN and RECORDDELIM_GIVEN and not the text; the default RECORDDELIM (a newline) reads as NULL so that the DDL does not repeat a newline as text. TIMEROUNDNANOS TRUE reads back as TIMEEXTRAZEROS true: the catalog cannot tell the two options apart. OTHER_OPTIONS is 'SET' when an option that the DDL rule does not render has a value (REJECTFILE, CODESET, DISTSTATS, NULLINDICATOR, LAYOUT, LOGFILE, BADFILE, RECORDLENGTH and, on NPS 11, CLOUD_CONNSTRING); NPS refuses LOGFILE and BADFILE ('not yet supported') and RECORDLENGTH for the TEXT format (live). DATAOBJECT_QUOTE is 'YES' when the path holds a single quote: NPS stores such a path one character short ('/tmp/a''b''c.dat' reads back as /tmp/a'b'c.da, live 7.2 and 11.2), so the catalog does not hold the path and the DDL rule refuses the table. This row holds every NPS 11 release (11.0 to 11.3 are one version for this file). NPS 11 adds CLOUD_CONNSTRING (a cloud data source); the lab cannot create one (11.2 needs a cloud pod: 'Mandatory arg uniqueId or env variable POD_NAMESPACE not set'), so a cloud external table makes OTHER_OPTIONS 'SET' and the DDL rule refuses it.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"external_table\",\012"
    "      \"rule_order\": 20,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": \"7.2\",\012"
    "      \"view\": \"_v_external\",\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"not_found\",\012"
    "      \"sql\": \"SELECT e.database, e.schema, e.tablename, t.description, o.extobjname AS dataobject, e.delim, e.escape, e.nullvalue, e.nullvalue IS NOT NULL AS nullvalue_given, e.quotedvalue, e.requirequotes, COALESCE(e.maxerrors, 0) AS maxerrors, e.maxrows, e.skiprows, e.fillrecord, e.truncstring, e.crinstring, e.ctrlchars, e.lfinstring, e.ignorezero, e.datestyle, COALESCE(e.datedelim, '') AS datedelim, e.timestyle, COALESCE(e.timedelim, '') AS timedelim, COALESCE(e.datetimedelim, '') AS datetimedelim, COALESCE(e.meridiandelim, '') AS meridiandelim, e.decimaldelim, e.boolstyle, e.encoding, e.y2base, e.logdir, e.remotesource, e.socketbufsize, e.includezeroseconds, e.timeextrazeros, e.disablenfc, e.includeheader, e.adjustdistzeroint, CASE WHEN e.recorddelim = chr(10) THEN NULL ELSE e.recorddelim END AS recorddelim, e.recorddelim IS NOT NULL AND e.recorddelim <> chr(10) AS recorddelim_given, e.format, e.compress, CASE WHEN e.rejectfile IS NULL AND e.codeset IS NULL AND e.diststats IS NULL AND e.nullindicator IS NULL AND e.layout IS NULL AND e.logfile IS NULL AND e.badfile IS NULL AND e.recordlength IS NULL THEN 'NONE' ELSE 'SET' END AS other_options, CASE WHEN o.extobjname LIKE '%''%' THEN 'YES' ELSE 'NO' END AS dataobject_quote FROM {FROM} e JOIN {FROM:_v_extobject} o ON o.objid = e.relid JOIN {FROM:_v_table} t ON t.objid = e.relid WHERE e.schema = :schema AND e.tablename = :relation\",\012"
    "      \"params\": [\012"
    "        {\012"
    "          \"name\": \"database\",\012"
    "          \"kind\": \"identifier\",\012"
    "          \"required\": false,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"schema\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        },\012"
    "        {\012"
    "          \"name\": \"relation\",\012"
    "          \"kind\": \"value\",\012"
    "          \"required\": true,\012"
    "          \"default\": null\012"
    "        }\012"
    "      ],\012"
    "      \"columns\": [\012"
    "        \"database\",\012"
    "        \"schema\",\012"
    "        \"tablename\",\012"
    "        \"description\",\012"
    "        \"dataobject\",\012"
    "        \"delim\",\012"
    "        \"escape\",\012"
    "        \"nullvalue\",\012"
    "        \"nullvalue_given\",\012"
    "        \"quotedvalue\",\012"
    "        \"requirequotes\",\012"
    "        \"maxerrors\",\012"
    "        \"maxrows\",\012"
    "        \"skiprows\",\012"
    "        \"fillrecord\",\012"
    "        \"truncstring\",\012"
    "        \"crinstring\",\012"
    "        \"ctrlchars\",\012"
    "        \"lfinstring\",\012"
    "        \"ignorezero\",\012"
    "        \"datestyle\",\012"
    "        \"datedelim\",\012"
    "        \"timestyle\",\012"
    "        \"timedelim\",\012"
    "        \"datetimedelim\",\012"
    "        \"meridiandelim\",\012"
    "        \"decimaldelim\",\012"
    "        \"boolstyle\",\012"
    "        \"encoding\",\012"
    "        \"y2base\",\012"
    "        \"logdir\",\012"
    "        \"remotesource\",\012"
    "        \"socketbufsize\",\012"
    "        \"includezeroseconds\",\012"
    "        \"timeextrazeros\",\012"
    "        \"disablenfc\",\012"
    "        \"includeheader\",\012"
    "        \"adjustdistzeroint\",\012"
    "        \"recorddelim\",\012"
    "        \"recorddelim_given\",\012"
    "        \"format\",\012"
    "        \"compress\",\012"
    "        \"other_options\",\012"
    "        \"dataobject_quote\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"DDL external_table\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 3)\",\012"
    "      \"first_seen\": \"2026-12-12\",\012"
    "      \"last_confirmed\": \"2026-12-12\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"One external table: _v_external joined with _v_extobject (RELID = OBJID; EXTOBJNAME is the DATAOBJECT path) and _v_table (the comment). No row means no such external table. Live facts (7.2 and 11.2): NPS fills a default for an option that the CREATE does not give (DELIM '|', DATESTYLE 'YMD', NULLVALUE 'NULL', QUOTEDVALUE 'NO', BOOLSTYLE '1_0', TIMESTYLE '24HOUR', DATEDELIM '-', TIMEDELIM ':', DATETIMEDELIM ' ', MERIDIANDELIM ' ', LOGDIR '/tmp', MAXERRORS 1, SOCKETBUFSIZE 8388608, RECORDDELIM newline, FORMAT 'TEXT', COMPRESS 'FALSE', ENCODING 'INTERNAL'). A BOOLEAN option reads back true, or NULL for FALSE and for not given. REMOTESOURCE reads back upper case ('ODBC') or NULL. DELIMITER '\\\\t' and DELIMITER 9 both store a TAB character; RECORDDELIM '\\\\r\\\\n' stores the 4 characters as typed. Normalisations: DATEDELIM '', TIMEDELIM '', DATETIMEDELIM '' and MERIDIANDELIM '' read back as NULL, so COALESCE gives '' (NULL here means 'empty', not 'default'); NULLVALUE '' and RECORDDELIM '' read back as '', so the rule tests NULLVALUE_GIVEN and RECORDDELIM_GIVEN and not the text; the default RECORDDELIM (a newline) reads as NULL so that the DDL does not repeat a newline as text. TIMEROUNDNANOS TRUE reads back as TIMEEXTRAZEROS true: the catalog cannot tell the two options apart. OTHER_OPTIONS is 'SET' when an option that the DDL rule does not render has a value (REJECTFILE, CODESET, DISTSTATS, NULLINDICATOR, LAYOUT, LOGFILE, BADFILE, RECORDLENGTH and, on NPS 11, CLOUD_CONNSTRING); NPS refuses LOGFILE and BADFILE ('not yet supported') and RECORDLENGTH for the TEXT format (live). DATAOBJECT_QUOTE is 'YES' when the path holds a single quote: NPS stores such a path one character short ('/tmp/a''b''c.dat' reads back as /tmp/a'b'c.da, live 7.2 and 11.2), so the catalog does not hold the path and the DDL rule refuses the table. NPS 7.2 has no CLOUD_CONNSTRING column, and it reads MAXERRORS 0 back as NULL (NPS 11 reads 0, live 11.2; both fill 1 when the option is not given, live), so COALESCE gives 0.\"\012"
    "    },\012"
    "    {\012"
    "      \"key\": \"identifier_case\",\012"
    "      \"rule_order\": 10,\012"
    "      \"is_active\": true,\012"
    "      \"status\": \"enabled\",\012"
    "      \"min_nps\": \"7.2\",\012"
    "      \"max_nps\": null,\012"
    "      \"view\": null,\012"
    "      \"xdb_view\": null,\012"
    "      \"empty_means\": \"not_found\",\012"
    "      \"sql\": \"SELECT identifier_case\",\012"
    "      \"params\": [],\012"
    "      \"columns\": [\012"
    "        \"identifier_case\"\012"
    "      ],\012"
    "      \"used_by\": [\012"
    "        \"identifier_folds\"\012"
    "      ],\012"
    "      \"source\": \"live run 2026-12-13 on NPS 7.2.1.11-P2 and 11.2.1.10\",\012"
    "      \"first_seen\": \"2026-12-13\",\012"
    "      \"last_confirmed\": \"2026-12-13\",\012"
    "      \"reason_excluded\": null,\012"
    "      \"notes\": \"Gives 'UPPERCASE' on both lab appliances. The column is IDENTIFIER_CASE; an alias 'AS identifier_case' is a syntax error on NPS (a keyword). The section identifier_folds says what a driver does with the value.\"\012"
    "    }\012"
    "  ],\012"
    "  \"ddl\": {\012"
    "    \"_about\": \"DDL reconstruction rules as data (#943). A renderer picks the first active object row for the server version, in rule_order, as for the queries. It runs each query of 'sources' with the object parameters; the first row of 'object_source' is the object row. Each source keeps the 'empty_means' of its query: no row where it is 'not_found' is an error, never empty DDL, and more than one object row is an error too. Each guard of 'guards' must hold on the object row ({field, in: [values]} or {field, set: true}), else the renderer refuses with the guard reason. It then renders the clauses in 'clause_order'. A clause with 'new_statement' starts a new statement; with a 'source', each rendered row or group is a statement of its own. A clause without 'new_statement' adds its text to the current statement. The renderer gives the statements in order and adds 'statement_terminator' to each one that does not already end with it. Clause fields: 'source' (a source name; none means the object row only); 'if' (a field: render only a row where it is true); 'if_set' (a field: render only a row where it is not NULL and not ''); 'group_by' (a field: render once for each group of rows with the same value, in the order of the first row; '*' makes one group of all rows); 'lists' ({name: field}: in a group, the field of each row as a quoted identifier, joined with ', '); 'template'; 'separator' (between rendered rows or groups); 'prefix' and 'suffix' (around the joined text when it is not empty); 'if_empty' (the text when the source has no row); 'parts' ({name: {if or if_set, then, else}}: a template chosen by a field). Placeholders: {field} the raw text, {field:ident} a quoted identifier (\\\" doubled), {field:literal} a string literal (' doubled). A field comes from the current row, then the object row, then the parameters. A field is true when it is boolean true, a number other than 0, or a text other than '', 'f', 'false', '0', 'no' (any case); NULL is false. Use 'if' only for a BOOLEAN column and 'if_set' for a value: with 'if', a DEFAULT 0 reads as false (the live round trip lost one). The live run renders each active object, drops the object, runs the DDL and compares the catalog rows before and after.\",\012"
    "    \"statement_terminator\": \";\",\012"
    "    \"objects\": [\012"
    "      {\012"
    "        \"object\": \"table\",\012"
    "        \"rule_order\": 10,\012"
    "        \"is_active\": true,\012"
    "        \"status\": \"enabled\",\012"
    "        \"min_nps\": \"7.2\",\012"
    "        \"max_nps\": null,\012"
    "        \"params\": [\012"
    "          {\012"
    "            \"name\": \"database\",\012"
    "            \"kind\": \"identifier\",\012"
    "            \"required\": false,\012"
    "            \"default\": null\012"
    "          },\012"
    "          {\012"
    "            \"name\": \"schema\",\012"
    "            \"kind\": \"value\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          },\012"
    "          {\012"
    "            \"name\": \"relation\",\012"
    "            \"kind\": \"value\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          }\012"
    "        ],\012"
    "        \"sources\": {\012"
    "          \"table\": \"table\",\012"
    "          \"columns\": \"columns\",\012"
    "          \"primary_key\": \"primary_key\",\012"
    "          \"unique_keys\": \"unique_keys\",\012"
    "          \"foreign_keys\": \"foreign_keys\",\012"
    "          \"distribution_columns\": \"distribution_columns\",\012"
    "          \"organize_columns\": \"organize_columns\"\012"
    "        },\012"
    "        \"object_source\": \"table\",\012"
    "        \"guards\": [\012"
    "          {\012"
    "            \"field\": \"objtype\",\012"
    "            \"in\": [\012"
    "              \"TABLE\"\012"
    "            ],\012"
    "            \"reason\": \"only a permanent table: an EXTERNAL TABLE or a TEMP TABLE needs other DDL\"\012"
    "          }\012"
    "        ],\012"
    "        \"clause_order\": [\012"
    "          \"create\",\012"
    "          \"columns\",\012"
    "          \"primary_key\",\012"
    "          \"unique_keys\",\012"
    "          \"foreign_keys\",\012"
    "          \"close\",\012"
    "          \"distribute\",\012"
    "          \"organize\",\012"
    "          \"table_comment\",\012"
    "          \"column_comments\"\012"
    "        ],\012"
    "        \"clauses\": {\012"
    "          \"create\": {\012"
    "            \"new_statement\": true,\012"
    "            \"template\": \"CREATE TABLE {schema:ident}.{tablename:ident}\\n(\\n\"\012"
    "          },\012"
    "          \"columns\": {\012"
    "            \"source\": \"columns\",\012"
    "            \"template\": \"    {attname:ident} {format_type}{default}{not_null}\",\012"
    "            \"separator\": \",\\n\",\012"
    "            \"parts\": {\012"
    "              \"default\": {\012"
    "                \"if_set\": \"coldefault\",\012"
    "                \"then\": \" DEFAULT {coldefault}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"not_null\": {\012"
    "                \"if\": \"attnotnull\",\012"
    "                \"then\": \" NOT NULL\",\012"
    "                \"else\": \"\"\012"
    "              }\012"
    "            }\012"
    "          },\012"
    "          \"primary_key\": {\012"
    "            \"source\": \"primary_key\",\012"
    "            \"group_by\": \"constraintname\",\012"
    "            \"lists\": {\012"
    "              \"columns\": \"attname\"\012"
    "            },\012"
    "            \"template\": \",\\n    CONSTRAINT {constraintname:ident} PRIMARY KEY ({columns})\"\012"
    "          },\012"
    "          \"unique_keys\": {\012"
    "            \"source\": \"unique_keys\",\012"
    "            \"group_by\": \"constraintname\",\012"
    "            \"lists\": {\012"
    "              \"columns\": \"attname\"\012"
    "            },\012"
    "            \"template\": \",\\n    CONSTRAINT {constraintname:ident} UNIQUE ({columns})\"\012"
    "          },\012"
    "          \"foreign_keys\": {\012"
    "            \"source\": \"foreign_keys\",\012"
    "            \"group_by\": \"constraintname\",\012"
    "            \"lists\": {\012"
    "              \"columns\": \"attname\",\012"
    "              \"pk_columns\": \"pkattname\"\012"
    "            },\012"
    "            \"template\": \",\\n    CONSTRAINT {constraintname:ident} FOREIGN KEY ({columns}) REFERENCES {pkschema:ident}.{pkrelation:ident} ({pk_columns}) ON UPDATE {updt_type} ON DELETE {del_type}\"\012"
    "          },\012"
    "          \"close\": {\012"
    "            \"template\": \"\\n)\\n\"\012"
    "          },\012"
    "          \"distribute\": {\012"
    "            \"source\": \"distribution_columns\",\012"
    "            \"group_by\": \"*\",\012"
    "            \"lists\": {\012"
    "              \"columns\": \"attname\"\012"
    "            },\012"
    "            \"template\": \"DISTRIBUTE ON ({columns})\",\012"
    "            \"if_empty\": \"DISTRIBUTE ON RANDOM\"\012"
    "          },\012"
    "          \"organize\": {\012"
    "            \"source\": \"organize_columns\",\012"
    "            \"group_by\": \"*\",\012"
    "            \"lists\": {\012"
    "              \"columns\": \"attname\"\012"
    "            },\012"
    "            \"template\": \"\\nORGANIZE ON ({columns})\"\012"
    "          },\012"
    "          \"table_comment\": {\012"
    "            \"if_set\": \"description\",\012"
    "            \"new_statement\": true,\012"
    "            \"template\": \"COMMENT ON TABLE {schema:ident}.{tablename:ident} IS {description:literal}\"\012"
    "          },\012"
    "          \"column_comments\": {\012"
    "            \"source\": \"columns\",\012"
    "            \"if_set\": \"description\",\012"
    "            \"new_statement\": true,\012"
    "            \"template\": \"COMMENT ON COLUMN {schema:ident}.{tablename:ident}.{attname:ident} IS {description:literal}\"\012"
    "          }\012"
    "        },\012"
    "        \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "        \"first_seen\": \"2026-12-11\",\012"
    "        \"last_confirmed\": \"2026-12-11\",\012"
    "        \"reason_excluded\": null,\012"
    "        \"notes\": \"Clause order of NPS CREATE TABLE: columns, table constraints, DISTRIBUTE ON, ORGANIZE ON. A table with a foreign key needs the referred table first.\"\012"
    "      },\012"
    "      {\012"
    "        \"object\": \"view\",\012"
    "        \"rule_order\": 10,\012"
    "        \"is_active\": true,\012"
    "        \"status\": \"enabled\",\012"
    "        \"min_nps\": \"7.2\",\012"
    "        \"max_nps\": null,\012"
    "        \"params\": [\012"
    "          {\012"
    "            \"name\": \"database\",\012"
    "            \"kind\": \"identifier\",\012"
    "            \"required\": false,\012"
    "            \"default\": null\012"
    "          },\012"
    "          {\012"
    "            \"name\": \"schema\",\012"
    "            \"kind\": \"value\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          },\012"
    "          {\012"
    "            \"name\": \"view\",\012"
    "            \"kind\": \"value\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          }\012"
    "        ],\012"
    "        \"sources\": {\012"
    "          \"view\": \"view\"\012"
    "        },\012"
    "        \"object_source\": \"view\",\012"
    "        \"guards\": [\012"
    "          {\012"
    "            \"field\": \"objtype\",\012"
    "            \"in\": [\012"
    "              \"VIEW\"\012"
    "            ],\012"
    "            \"reason\": \"a materialized view, system view or management view is not rendered as CREATE VIEW\"\012"
    "          }\012"
    "        ],\012"
    "        \"clause_order\": [\012"
    "          \"create\",\012"
    "          \"comment\"\012"
    "        ],\012"
    "        \"clauses\": {\012"
    "          \"create\": {\012"
    "            \"new_statement\": true,\012"
    "            \"template\": \"CREATE OR REPLACE VIEW {schema:ident}.{viewname:ident} AS\\n{definition}\"\012"
    "          },\012"
    "          \"comment\": {\012"
    "            \"if_set\": \"description\",\012"
    "            \"new_statement\": true,\012"
    "            \"template\": \"COMMENT ON VIEW {schema:ident}.{viewname:ident} IS {description:literal}\"\012"
    "          }\012"
    "        },\012"
    "        \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "        \"first_seen\": \"2026-12-11\",\012"
    "        \"last_confirmed\": \"2026-12-13\",\012"
    "        \"reason_excluded\": null,\012"
    "        \"notes\": \"DEFINITION already ends with ';', so the renderer adds no second terminator. The guard on OBJTYPE refuses a materialized, system or management view (live 2026-12-13).\"\012"
    "      },\012"
    "      {\012"
    "        \"object\": \"procedure\",\012"
    "        \"rule_order\": 10,\012"
    "        \"is_active\": true,\012"
    "        \"status\": \"enabled\",\012"
    "        \"min_nps\": \"7.2\",\012"
    "        \"max_nps\": null,\012"
    "        \"params\": [\012"
    "          {\012"
    "            \"name\": \"database\",\012"
    "            \"kind\": \"identifier\",\012"
    "            \"required\": false,\012"
    "            \"default\": null\012"
    "          },\012"
    "          {\012"
    "            \"name\": \"schema\",\012"
    "            \"kind\": \"value\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          },\012"
    "          {\012"
    "            \"name\": \"procedure\",\012"
    "            \"kind\": \"value\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          },\012"
    "          {\012"
    "            \"name\": \"arguments\",\012"
    "            \"kind\": \"value\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          }\012"
    "        ],\012"
    "        \"sources\": {\012"
    "          \"procedure\": \"procedure_definition\"\012"
    "        },\012"
    "        \"object_source\": \"procedure\",\012"
    "        \"guards\": [],\012"
    "        \"clause_order\": [\012"
    "          \"create\",\012"
    "          \"comment\"\012"
    "        ],\012"
    "        \"clauses\": {\012"
    "          \"create\": {\012"
    "            \"new_statement\": true,\012"
    "            \"template\": \"CREATE OR REPLACE PROCEDURE {schema:ident}.{procedure:ident}{argument_list}\\nRETURNS {returns}\\n{execute_as}\\nLANGUAGE NZPLSQL AS\\nBEGIN_PROC{proceduresource}END_PROC\",\012"
    "            \"parts\": {\012"
    "              \"argument_list\": {\012"
    "                \"if\": \"varargs\",\012"
    "                \"then\": \"(VARARGS)\",\012"
    "                \"else\": \"{arguments}\"\012"
    "              },\012"
    "              \"execute_as\": {\012"
    "                \"if\": \"executedasowner\",\012"
    "                \"then\": \"EXECUTE AS OWNER\",\012"
    "                \"else\": \"EXECUTE AS CALLER\"\012"
    "              }\012"
    "            }\012"
    "          },\012"
    "          \"comment\": {\012"
    "            \"if_set\": \"description\",\012"
    "            \"new_statement\": true,\012"
    "            \"template\": \"COMMENT ON PROCEDURE {schema:ident}.{procedure:ident}{arguments} IS {description:literal}\"\012"
    "          }\012"
    "        },\012"
    "        \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "        \"first_seen\": \"2026-12-11\",\012"
    "        \"last_confirmed\": \"2026-12-11\",\012"
    "        \"reason_excluded\": null,\012"
    "        \"notes\": \"\"\012"
    "      },\012"
    "      {\012"
    "        \"object\": \"synonym\",\012"
    "        \"rule_order\": 10,\012"
    "        \"is_active\": true,\012"
    "        \"status\": \"enabled\",\012"
    "        \"min_nps\": \"7.2\",\012"
    "        \"max_nps\": null,\012"
    "        \"params\": [\012"
    "          {\012"
    "            \"name\": \"database\",\012"
    "            \"kind\": \"identifier\",\012"
    "            \"required\": false,\012"
    "            \"default\": null\012"
    "          },\012"
    "          {\012"
    "            \"name\": \"schema\",\012"
    "            \"kind\": \"value\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          },\012"
    "          {\012"
    "            \"name\": \"synonym\",\012"
    "            \"kind\": \"value\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          }\012"
    "        ],\012"
    "        \"sources\": {\012"
    "          \"synonym\": \"synonym\"\012"
    "        },\012"
    "        \"object_source\": \"synonym\",\012"
    "        \"guards\": [],\012"
    "        \"clause_order\": [\012"
    "          \"create\"\012"
    "        ],\012"
    "        \"clauses\": {\012"
    "          \"create\": {\012"
    "            \"new_statement\": true,\012"
    "            \"template\": \"CREATE SYNONYM {schema:ident}.{synonym_name:ident} FOR {refdatabase:ident}.{refschema:ident}.{refobjname:ident}\"\012"
    "          }\012"
    "        },\012"
    "        \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "        \"first_seen\": \"2026-12-11\",\012"
    "        \"last_confirmed\": \"2026-12-11\",\012"
    "        \"reason_excluded\": null,\012"
    "        \"notes\": \"A schema-qualified synonym name works on 7.2 and 11.2.\"\012"
    "      },\012"
    "      {\012"
    "        \"object\": \"sequence\",\012"
    "        \"rule_order\": 10,\012"
    "        \"is_active\": true,\012"
    "        \"status\": \"enabled\",\012"
    "        \"min_nps\": \"7.2\",\012"
    "        \"max_nps\": null,\012"
    "        \"params\": [\012"
    "          {\012"
    "            \"name\": \"database\",\012"
    "            \"kind\": \"identifier\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          },\012"
    "          {\012"
    "            \"name\": \"schema\",\012"
    "            \"kind\": \"identifier\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          },\012"
    "          {\012"
    "            \"name\": \"sequence\",\012"
    "            \"kind\": \"identifier\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          }\012"
    "        ],\012"
    "        \"sources\": {\012"
    "          \"sequence\": \"sequence_attributes\"\012"
    "        },\012"
    "        \"object_source\": \"sequence\",\012"
    "        \"guards\": [\012"
    "          {\012"
    "            \"field\": \"data_type\",\012"
    "            \"set\": true,\012"
    "            \"reason\": \"the sequence has a DATATYPE OID that sequence_attributes does not know\"\012"
    "          }\012"
    "        ],\012"
    "        \"clause_order\": [\012"
    "          \"create\"\012"
    "        ],\012"
    "        \"clauses\": {\012"
    "          \"create\": {\012"
    "            \"new_statement\": true,\012"
    "            \"template\": \"CREATE SEQUENCE {schema:ident}.{sequence:ident} AS {data_type} START WITH {start_with} INCREMENT BY {increment_by} MINVALUE {min_value} MAXVALUE {max_value} {cycle}\",\012"
    "            \"parts\": {\012"
    "              \"cycle\": {\012"
    "                \"if\": \"is_cycled\",\012"
    "                \"then\": \"CYCLE\",\012"
    "                \"else\": \"NO CYCLE\"\012"
    "              }\012"
    "            }\012"
    "          }\012"
    "        },\012"
    "        \"source\": \"live run 2026-12-11 on NPS 7.2.1.11-P2 and 11.2.1.10 (#943)\",\012"
    "        \"first_seen\": \"2026-12-11\",\012"
    "        \"last_confirmed\": \"2026-12-11\",\012"
    "        \"reason_excluded\": null,\012"
    "        \"notes\": \"CREATE SEQUENCE on NPS has no CACHE clause; NPS sets the cache itself, and the default differs by version (see 'sequence_attributes').\"\012"
    "      },\012"
    "      {\012"
    "        \"object\": \"external_table\",\012"
    "        \"rule_order\": 10,\012"
    "        \"is_active\": true,\012"
    "        \"status\": \"enabled\",\012"
    "        \"min_nps\": \"7.2\",\012"
    "        \"max_nps\": null,\012"
    "        \"params\": [\012"
    "          {\012"
    "            \"name\": \"database\",\012"
    "            \"kind\": \"identifier\",\012"
    "            \"required\": false,\012"
    "            \"default\": null\012"
    "          },\012"
    "          {\012"
    "            \"name\": \"schema\",\012"
    "            \"kind\": \"value\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          },\012"
    "          {\012"
    "            \"name\": \"relation\",\012"
    "            \"kind\": \"value\",\012"
    "            \"required\": true,\012"
    "            \"default\": null\012"
    "          }\012"
    "        ],\012"
    "        \"sources\": {\012"
    "          \"external_table\": \"external_table\",\012"
    "          \"columns\": \"columns\"\012"
    "        },\012"
    "        \"object_source\": \"external_table\",\012"
    "        \"guards\": [\012"
    "          {\012"
    "            \"field\": \"format\",\012"
    "            \"in\": [\012"
    "              \"TEXT\"\012"
    "            ],\012"
    "            \"reason\": \"a fixed-length or compressed external table needs LAYOUT or the internal format; the file does not reconstruct it\"\012"
    "          },\012"
    "          {\012"
    "            \"field\": \"compress\",\012"
    "            \"in\": [\012"
    "              \"FALSE\"\012"
    "            ],\012"
    "            \"reason\": \"a fixed-length or compressed external table needs LAYOUT or the internal format; the file does not reconstruct it\"\012"
    "          },\012"
    "          {\012"
    "            \"field\": \"other_options\",\012"
    "            \"in\": [\012"
    "              \"NONE\"\012"
    "            ],\012"
    "            \"reason\": \"the external table has an option that this rule does not render (a cloud connection string, LAYOUT, RECORDLENGTH, NULLINDICATOR, LOGFILE, BADFILE, REJECTFILE, CODESET or DISTSTATS): the DDL would lose it\"\012"
    "          },\012"
    "          {\012"
    "            \"field\": \"dataobject_quote\",\012"
    "            \"in\": [\012"
    "              \"NO\"\012"
    "            ],\012"
    "            \"reason\": \"the DATAOBJECT path holds a single quote: NPS stores such a path one character short, so the catalog does not hold the real path\"\012"
    "          }\012"
    "        ],\012"
    "        \"clause_order\": [\012"
    "          \"create\",\012"
    "          \"columns\",\012"
    "          \"using\",\012"
    "          \"table_comment\",\012"
    "          \"column_comments\"\012"
    "        ],\012"
    "        \"clauses\": {\012"
    "          \"create\": {\012"
    "            \"new_statement\": true,\012"
    "            \"template\": \"CREATE EXTERNAL TABLE {schema:ident}.{tablename:ident}\\n(\\n\"\012"
    "          },\012"
    "          \"columns\": {\012"
    "            \"source\": \"columns\",\012"
    "            \"template\": \"    {attname:ident} {format_type}{default}{not_null}\",\012"
    "            \"separator\": \",\\n\",\012"
    "            \"parts\": {\012"
    "              \"default\": {\012"
    "                \"if_set\": \"coldefault\",\012"
    "                \"then\": \" DEFAULT {coldefault}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"not_null\": {\012"
    "                \"if\": \"attnotnull\",\012"
    "                \"then\": \" NOT NULL\",\012"
    "                \"else\": \"\"\012"
    "              }\012"
    "            }\012"
    "          },\012"
    "          \"using\": {\012"
    "            \"template\": \"\\n)\\nUSING\\n(\\n    DATAOBJECT ({dataobject:literal}){o_delimiter}{o_escapechar}{o_nullvalue}{o_quotedvalue}{o_requirequotes}{o_maxerrors}{o_maxrows}{o_skiprows}{o_fillrecord}{o_truncstring}{o_crinstring}{o_ctrlchars}{o_lfinstring}{o_ignorezero}{o_datestyle}\\n    DATEDELIM {datedelim:literal}{o_timestyle}\\n    TIMEDELIM {timedelim:literal}\\n    DATETIMEDELIM {datetimedelim:literal}\\n    MERIDIANDELIM {meridiandelim:literal}{o_decimaldelim}{o_boolstyle}{o_encoding}{o_y2base}{o_logdir}{o_remotesource}{o_socketbufsize}{o_includezeroseconds}{o_timeextrazeros}{o_disablenfc}{o_includeheader}{o_adjustdistzeroint}{o_recorddelim}{o_format}{o_compress}\\n)\",\012"
    "            \"parts\": {\012"
    "              \"o_delimiter\": {\012"
    "                \"if_set\": \"delim\",\012"
    "                \"then\": \"\\n    DELIMITER {delim:literal}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_escapechar\": {\012"
    "                \"if_set\": \"escape\",\012"
    "                \"then\": \"\\n    ESCAPECHAR {escape:literal}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_nullvalue\": {\012"
    "                \"if\": \"nullvalue_given\",\012"
    "                \"then\": \"\\n    NULLVALUE {nullvalue:literal}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_quotedvalue\": {\012"
    "                \"if_set\": \"quotedvalue\",\012"
    "                \"then\": \"\\n    QUOTEDVALUE {quotedvalue:literal}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_requirequotes\": {\012"
    "                \"if\": \"requirequotes\",\012"
    "                \"then\": \"\\n    REQUIREQUOTES TRUE\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_maxerrors\": {\012"
    "                \"if_set\": \"maxerrors\",\012"
    "                \"then\": \"\\n    MAXERRORS {maxerrors}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_maxrows\": {\012"
    "                \"if_set\": \"maxrows\",\012"
    "                \"then\": \"\\n    MAXROWS {maxrows}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_skiprows\": {\012"
    "                \"if_set\": \"skiprows\",\012"
    "                \"then\": \"\\n    SKIPROWS {skiprows}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_fillrecord\": {\012"
    "                \"if\": \"fillrecord\",\012"
    "                \"then\": \"\\n    FILLRECORD TRUE\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_truncstring\": {\012"
    "                \"if\": \"truncstring\",\012"
    "                \"then\": \"\\n    TRUNCSTRING TRUE\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_crinstring\": {\012"
    "                \"if\": \"crinstring\",\012"
    "                \"then\": \"\\n    CRINSTRING TRUE\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_ctrlchars\": {\012"
    "                \"if\": \"ctrlchars\",\012"
    "                \"then\": \"\\n    CTRLCHARS TRUE\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_lfinstring\": {\012"
    "                \"if\": \"lfinstring\",\012"
    "                \"then\": \"\\n    LFINSTRING TRUE\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_ignorezero\": {\012"
    "                \"if\": \"ignorezero\",\012"
    "                \"then\": \"\\n    IGNOREZERO TRUE\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_datestyle\": {\012"
    "                \"if_set\": \"datestyle\",\012"
    "                \"then\": \"\\n    DATESTYLE {datestyle:literal}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_timestyle\": {\012"
    "                \"if_set\": \"timestyle\",\012"
    "                \"then\": \"\\n    TIMESTYLE {timestyle:literal}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_decimaldelim\": {\012"
    "                \"if_set\": \"decimaldelim\",\012"
    "                \"then\": \"\\n    DECIMALDELIM {decimaldelim:literal}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_boolstyle\": {\012"
    "                \"if_set\": \"boolstyle\",\012"
    "                \"then\": \"\\n    BOOLSTYLE {boolstyle:literal}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_encoding\": {\012"
    "                \"if_set\": \"encoding\",\012"
    "                \"then\": \"\\n    ENCODING {encoding:literal}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_y2base\": {\012"
    "                \"if_set\": \"y2base\",\012"
    "                \"then\": \"\\n    Y2BASE {y2base}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_logdir\": {\012"
    "                \"if_set\": \"logdir\",\012"
    "                \"then\": \"\\n    LOGDIR {logdir:literal}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_remotesource\": {\012"
    "                \"if_set\": \"remotesource\",\012"
    "                \"then\": \"\\n    REMOTESOURCE {remotesource:literal}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_socketbufsize\": {\012"
    "                \"if_set\": \"socketbufsize\",\012"
    "                \"then\": \"\\n    SOCKETBUFSIZE {socketbufsize}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_includezeroseconds\": {\012"
    "                \"if\": \"includezeroseconds\",\012"
    "                \"then\": \"\\n    INCLUDEZEROSECONDS TRUE\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_timeextrazeros\": {\012"
    "                \"if\": \"timeextrazeros\",\012"
    "                \"then\": \"\\n    TIMEEXTRAZEROS TRUE\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_disablenfc\": {\012"
    "                \"if\": \"disablenfc\",\012"
    "                \"then\": \"\\n    DISABLENFC TRUE\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_includeheader\": {\012"
    "                \"if\": \"includeheader\",\012"
    "                \"then\": \"\\n    INCLUDEHEADER TRUE\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_adjustdistzeroint\": {\012"
    "                \"if\": \"adjustdistzeroint\",\012"
    "                \"then\": \"\\n    ADJUSTDISTZEROINT TRUE\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_recorddelim\": {\012"
    "                \"if\": \"recorddelim_given\",\012"
    "                \"then\": \"\\n    RECORDDELIM {recorddelim:literal}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_format\": {\012"
    "                \"if_set\": \"format\",\012"
    "                \"then\": \"\\n    FORMAT {format:literal}\",\012"
    "                \"else\": \"\"\012"
    "              },\012"
    "              \"o_compress\": {\012"
    "                \"if_set\": \"compress\",\012"
    "                \"then\": \"\\n    COMPRESS {compress:literal}\",\012"
    "                \"else\": \"\"\012"
    "              }\012"
    "            }\012"
    "          },\012"
    "          \"table_comment\": {\012"
    "            \"if_set\": \"description\",\012"
    "            \"new_statement\": true,\012"
    "            \"template\": \"COMMENT ON TABLE {schema:ident}.{tablename:ident} IS {description:literal}\"\012"
    "          },\012"
    "          \"column_comments\": {\012"
    "            \"source\": \"columns\",\012"
    "            \"if_set\": \"description\",\012"
    "            \"new_statement\": true,\012"
    "            \"template\": \"COMMENT ON COLUMN {schema:ident}.{tablename:ident}.{attname:ident} IS {description:literal}\"\012"
    "          }\012"
    "        },\012"
    "        \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 4)\",\012"
    "        \"first_seen\": \"2026-12-12\",\012"
    "        \"last_confirmed\": \"2026-12-12\",\012"
    "        \"reason_excluded\": null,\012"
    "        \"notes\": \"CREATE EXTERNAL TABLE with the columns and USING (DATAOBJECT ... options). Every option that the catalog holds is rendered, the defaults too, so the round trip gives the same _v_external row. Text values are literals (NPS accepts a quoted value for every text option, live, and a TAB or a newline inside the literal). A BOOLEAN option renders as '<OPTION> TRUE' only when it is true: FALSE reads back NULL, the same as not given. Numbers (MAXERRORS, MAXROWS, SKIPROWS, Y2BASE, SOCKETBUFSIZE) are raw. TIMEROUNDNANOS renders as TIMEEXTRAZEROS (the catalog holds the two in one column). The live round trip renders two ICX_CAT_* external tables with many options, drops them, runs the DDL and compares the external_table and columns rows.\"\012"
    "      }\012"
    "    ],\012"
    "    \"export\": {\012"
    "      \"_about\": \"The order of a DDL export of one schema (CATALOG-AND-LOAD.md section 5). The export holds six kinds: sequence, table, external_table, view, procedure and synonym. It does not export functions, aggregates, libraries, materialized views or other kinds, and it does not refuse a schema that holds them. First the reader runs 'schema_check': it runs that 'list_query' with its 'list_args' and 'list_values' (as below) and needs a row whose 'match_field' equals the schema exactly; no such row is a not-found error (a schema that does not exist; the reader has folded a plain name first, see identifier_folds, so 'admin' finds ADMIN and the quoted name '\\\"admin\\\"' finds no schema on an UPPERCASE system). An empty or missing schema name is an error. Then the reader takes the rows of 'order' in rule_order that are active and whose version range holds the server version. An 'objects' filter is a list of kinds; the reader folds each kind to lower case. A filter that is a plain string, holds a value that is not text, or is empty is an error, and a kind in the filter with no such row is an error. For each row it runs 'list_query' with these parameters: each 'list_args' entry {param: argument} gives the export argument 'schema' or 'database' (an argument that goes to a 'like' parameter is escaped with parameter_contract.like_escape, so it matches the name exactly; an argument that is None is not given); each 'list_values' entry {param: value} gives the value as it is. With 'sort_field', the rows are sorted by that column, ascending, and rows with the same value keep the list order; without it they keep the order of the list query. For each listed row it renders the DDL object 'object' with the parameters 'ddl_params' {DDL param: list column}. The statements of the objects follow one another in that order. A DDL rule that refuses a listed object (a guard) or does not find it is an error that names the object; the export never skips a listed object and never returns a partial list. An existing schema with no object of the six kinds gives an empty list. Each object is at most once in the list.\",\012"
    "      \"schema_check\": {\012"
    "        \"list_query\": \"schemas\",\012"
    "        \"list_args\": {\012"
    "          \"database\": \"database\",\012"
    "          \"schema_pattern\": \"schema\"\012"
    "        },\012"
    "        \"list_values\": {\012"
    "          \"min_schemaid\": 0\012"
    "        },\012"
    "        \"match_field\": \"schema\",\012"
    "        \"notes\": \"NPS compares schema names with LIKE case by case: a name that reaches this query as 'admin' does not find ADMIN (live 7.2 and 11.2). The named export_ddl function folds a plain name first (identifier_folds), so 'admin' finds ADMIN and '\\\"admin\\\"' does not. min_schemaid 0 lets the check find every schema that exists.\"\012"
    "      },\012"
    "      \"order\": [\012"
    "        {\012"
    "          \"rule_order\": 10,\012"
    "          \"is_active\": true,\012"
    "          \"status\": \"enabled\",\012"
    "          \"min_nps\": \"7.2\",\012"
    "          \"max_nps\": null,\012"
    "          \"object\": \"sequence\",\012"
    "          \"list_query\": \"sequences\",\012"
    "          \"list_args\": {\012"
    "            \"database\": \"database\",\012"
    "            \"schema_pattern\": \"schema\"\012"
    "          },\012"
    "          \"list_values\": {},\012"
    "          \"ddl_params\": {\012"
    "            \"database\": \"database\",\012"
    "            \"schema\": \"schema\",\012"
    "            \"sequence\": \"seqname\"\012"
    "          },\012"
    "          \"sort_field\": null,\012"
    "          \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 5)\",\012"
    "          \"first_seen\": \"2026-12-12\",\012"
    "          \"last_confirmed\": \"2026-12-12\",\012"
    "          \"reason_excluded\": null,\012"
    "          \"notes\": \"First: a table column DEFAULT can read a sequence. The sequence DDL needs the database: it comes from the DATABASE column of the list row.\"\012"
    "        },\012"
    "        {\012"
    "          \"rule_order\": 20,\012"
    "          \"is_active\": true,\012"
    "          \"status\": \"enabled\",\012"
    "          \"min_nps\": \"7.2\",\012"
    "          \"max_nps\": null,\012"
    "          \"object\": \"table\",\012"
    "          \"list_query\": \"tables\",\012"
    "          \"list_args\": {\012"
    "            \"database\": \"database\",\012"
    "            \"schema_pattern\": \"schema\"\012"
    "          },\012"
    "          \"list_values\": {\012"
    "            \"objtype_pattern\": \"TABLE\"\012"
    "          },\012"
    "          \"ddl_params\": {\012"
    "            \"database\": \"database\",\012"
    "            \"schema\": \"schema\",\012"
    "            \"relation\": \"tablename\"\012"
    "          },\012"
    "          \"sort_field\": \"objid\",\012"
    "          \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 5)\",\012"
    "          \"first_seen\": \"2026-12-12\",\012"
    "          \"last_confirmed\": \"2026-12-12\",\012"
    "          \"reason_excluded\": null,\012"
    "          \"notes\": \"Only OBJTYPE 'TABLE' (a TEMP TABLE is not exported). In creation order (OBJID), so that the table that a foreign key refers to comes first. A foreign key that ALTER TABLE added later can refer to a table with a higher OBJID: then the export fails when it runs.\"\012"
    "        },\012"
    "        {\012"
    "          \"rule_order\": 30,\012"
    "          \"is_active\": true,\012"
    "          \"status\": \"enabled\",\012"
    "          \"min_nps\": \"7.2\",\012"
    "          \"max_nps\": null,\012"
    "          \"object\": \"external_table\",\012"
    "          \"list_query\": \"tables\",\012"
    "          \"list_args\": {\012"
    "            \"database\": \"database\",\012"
    "            \"schema_pattern\": \"schema\"\012"
    "          },\012"
    "          \"list_values\": {\012"
    "            \"objtype_pattern\": \"EXTERNAL TABLE\"\012"
    "          },\012"
    "          \"ddl_params\": {\012"
    "            \"database\": \"database\",\012"
    "            \"schema\": \"schema\",\012"
    "            \"relation\": \"tablename\"\012"
    "          },\012"
    "          \"sort_field\": null,\012"
    "          \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 5)\",\012"
    "          \"first_seen\": \"2026-12-12\",\012"
    "          \"last_confirmed\": \"2026-12-12\",\012"
    "          \"reason_excluded\": null,\012"
    "          \"notes\": \"The external table rule refuses a fixed-length, compressed or cloud external table: the export then fails and names the table.\"\012"
    "        },\012"
    "        {\012"
    "          \"rule_order\": 40,\012"
    "          \"is_active\": true,\012"
    "          \"status\": \"enabled\",\012"
    "          \"min_nps\": \"7.2\",\012"
    "          \"max_nps\": null,\012"
    "          \"object\": \"view\",\012"
    "          \"list_query\": \"plain_views\",\012"
    "          \"list_args\": {\012"
    "            \"database\": \"database\",\012"
    "            \"schema_pattern\": \"schema\"\012"
    "          },\012"
    "          \"list_values\": {},\012"
    "          \"ddl_params\": {\012"
    "            \"database\": \"database\",\012"
    "            \"schema\": \"schema\",\012"
    "            \"view\": \"viewname\"\012"
    "          },\012"
    "          \"sort_field\": \"objid\",\012"
    "          \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 5)\",\012"
    "          \"first_seen\": \"2026-12-12\",\012"
    "          \"last_confirmed\": \"2026-12-12\",\012"
    "          \"reason_excluded\": null,\012"
    "          \"notes\": \"plain_views lists only OBJTYPE 'VIEW': a materialized view is not exported. In creation order (OBJID): a view that reads another view comes after it.\"\012"
    "        },\012"
    "        {\012"
    "          \"rule_order\": 50,\012"
    "          \"is_active\": true,\012"
    "          \"status\": \"enabled\",\012"
    "          \"min_nps\": \"7.2\",\012"
    "          \"max_nps\": null,\012"
    "          \"object\": \"procedure\",\012"
    "          \"list_query\": \"procedures\",\012"
    "          \"list_args\": {\012"
    "            \"database\": \"database\",\012"
    "            \"schema_pattern\": \"schema\"\012"
    "          },\012"
    "          \"list_values\": {},\012"
    "          \"ddl_params\": {\012"
    "            \"database\": \"database\",\012"
    "            \"schema\": \"schema\",\012"
    "            \"procedure\": \"procedure\",\012"
    "            \"arguments\": \"arguments\"\012"
    "          },\012"
    "          \"sort_field\": null,\012"
    "          \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 5)\",\012"
    "          \"first_seen\": \"2026-12-12\",\012"
    "          \"last_confirmed\": \"2026-12-12\",\012"
    "          \"reason_excluded\": null,\012"
    "          \"notes\": \"One DDL for each overload (ARGUMENTS).\"\012"
    "        },\012"
    "        {\012"
    "          \"rule_order\": 60,\012"
    "          \"is_active\": true,\012"
    "          \"status\": \"enabled\",\012"
    "          \"min_nps\": \"7.2\",\012"
    "          \"max_nps\": null,\012"
    "          \"object\": \"synonym\",\012"
    "          \"list_query\": \"synonyms\",\012"
    "          \"list_args\": {\012"
    "            \"database\": \"database\",\012"
    "            \"schema_pattern\": \"schema\"\012"
    "          },\012"
    "          \"list_values\": {},\012"
    "          \"ddl_params\": {\012"
    "            \"database\": \"database\",\012"
    "            \"schema\": \"schema\",\012"
    "            \"synonym\": \"synonym_name\"\012"
    "          },\012"
    "          \"sort_field\": null,\012"
    "          \"source\": \"live run 2026-12-12 on NPS 7.2.1.11-P2 and 11.2.1.10 (CATALOG-AND-LOAD.md section 5)\",\012"
    "          \"first_seen\": \"2026-12-12\",\012"
    "          \"last_confirmed\": \"2026-12-12\",\012"
    "          \"reason_excluded\": null,\012"
    "          \"notes\": \"Last: a synonym names an object that must exist.\"\012"
    "        }\012"
    "      ]\012"
    "    }\012"
    "  }\012"
    "}\012";
/* END GENERATED catalog queries */

static sw_json *sw_cq_doc;
static const char *sw_cq_doc_err;
static void sw_cq_init(void)
{
    sw_cq_doc = swj_parse(sw_catalog_queries_json, sizeof sw_catalog_queries_json - 1,
                          &sw_cq_doc_err);
}

/* The parsed catalog file (one parse per process), or NULL with c->err. */
static const sw_json *sw_cq(smartwire_conn *c)
{
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, sw_cq_init);
    if (!sw_cq_doc) nz_set_err(c, "catalog: the built-in catalog-queries.json is not valid: %s",
                               sw_cq_doc_err ? sw_cq_doc_err : "?");
    return sw_cq_doc;
}

static const char *sw_cq_str(const sw_json *o, const char *key)
{
    const sw_json *j = swj_get(o, key);
    return j && j->t == SWJ_STR ? j->s : NULL;
}

/* 'Release 7.2.1.11-P2 [Build 7]' or '11.2.1.10' gives 11, 2, 1, 10.
 * Returns the count of numbers (0 = no version in the text). */
#define SW_VER_MAX 8
static int sw_ver_parse(const char *text, int *v)
{
    const char *p = strstr(text, "Release");
    p = p ? p + 7 : text;
    while (*p && !(*p >= '0' && *p <= '9')) p++;
    int n = 0;
    while (*p >= '0' && *p <= '9' && n < SW_VER_MAX) {
        long x = 0;
        while (*p >= '0' && *p <= '9') { if (x < 100000000) x = x * 10 + (*p - '0'); p++; }
        v[n++] = (int)x;
        if (*p != '.' || !(p[1] >= '0' && p[1] <= '9')) break;
        p++;
    }
    return n;
}

/* A bound compares on as many numbers as it has: max_nps "7.2" holds
 * 7.2.1.11. Returns <0, 0 or >0 for version against the bound. */
static int sw_ver_cmp(const int *ver, int nver, const char *bound)
{
    int b[SW_VER_MAX];
    int nb = sw_ver_parse(bound, b);
    for (int i = 0; i < nb; i++) {
        if (i >= nver) return -1;               /* the shorter version is the lower one */
        if (ver[i] != b[i]) return ver[i] < b[i] ? -1 : 1;
    }
    return 0;
}

/* A row of the catalog file is in use when it is active, has a rule_order
 * and its version range holds ver (nver = 0 takes no range). */
static int sw_row_applies(const sw_json *row, const int *ver, int nver)
{
    const sw_json *act = swj_get(row, "is_active"), *ord = swj_get(row, "rule_order");
    if (!act || act->t != SWJ_BOOL || !act->b || !ord || ord->t != SWJ_NUM) return 0;
    const char *lo = sw_cq_str(row, "min_nps"), *hi = sw_cq_str(row, "max_nps");
    if (nver && lo && sw_ver_cmp(ver, nver, lo) < 0) return 0;
    if (nver && hi && sw_ver_cmp(ver, nver, hi) > 0) return 0;
    return 1;
}

/* The first active row of rows[] whose field `kf` is `key` and whose version
 * range holds ver, in rule_order. nver = 0 takes no version range (only for
 * the version query itself). NULL with c->err when there is none. */
static const sw_json *sw_cq_pick(smartwire_conn *c, const sw_json *rows, const char *kf,
                                 const char *key, const int *ver, int nver, const char *what)
{
    const sw_json *best = NULL;
    double best_order = 0;
    int known = 0;
    for (int i = 0; rows && rows->t == SWJ_ARR && i < rows->n; i++) {
        const sw_json *row = rows->items[i];
        const char *k = sw_cq_str(row, kf);
        if (!k || strcmp(k, key) != 0) continue;
        known = 1;
        if (!sw_row_applies(row, ver, nver)) continue;
        const sw_json *ord = swj_get(row, "rule_order");
        if (!best || ord->num < best_order) { best = row; best_order = ord->num; }
    }
    if (!best) {
        char shown[64];
        sw_utf8_cut(shown, sizeof shown, key);
        if (!known) nz_set_err(c, "catalog: unknown %s \"%s\"; nothing was sent", what, shown);
        else nz_set_err(c, "catalog: no active row for the %s \"%s\" on this NPS version; "
                           "nothing was sent", what, shown);
    }
    return best;
}

/* A value of a NULL-ended list of name, value pairs; NULL when the name is
 * not there (or its value is NULL, which means "not given"). */
static const char *sw_pair_get(const char *const *pairs, const char *name)
{
    for (int i = 0; pairs && pairs[i]; i += 2)
        if (strcmp(pairs[i], name) == 0) return pairs[i + 1];
    return NULL;
}

static int sw_put_ident(nz_buf *out, const char *name)
{
    if (buf_putc(out, '"')) return -1;
    for (const char *q = name; *q; q++) {
        if (*q == '"' && buf_putc(out, '"')) return -1;
        if (buf_putc(out, *q)) return -1;
    }
    return buf_putc(out, '"');
}

static int sw_name_char(char ch, int first)
{
    return ch == '_' || (ch >= 'a' && ch <= 'z') || (!first && ch >= '0' && ch <= '9');
}

/* The value of one parameter of a query row: the given value, else the
 * default of the row. *out is NULL when there is none. Returns 0, or -1
 * with c->err (a required parameter with no value, an empty identifier, an
 * int that is not a number). numbuf holds a numeric default. */
static int sw_cq_param(smartwire_conn *c, const char *key, const sw_json *def,
                       const char *const *params, char *numbuf, size_t numlen, const char **out)
{
    const char *name = sw_cq_str(def, "name"), *kind = sw_cq_str(def, "kind");
    const sw_json *req = swj_get(def, "required"), *dfl = swj_get(def, "default");
    if (!name || !kind) { nz_set_err(c, "catalog: query \"%s\" has a bad params row", key); return -1; }
    const char *v = sw_pair_get(params, name);
    if (!v && dfl && dfl->t == SWJ_STR) v = dfl->s;
    if (!v && dfl && dfl->t == SWJ_NUM) { snprintf(numbuf, numlen, "%.0f", dfl->num); v = numbuf; }
    /* A NULL bind would give "schema LIKE NULL": zero rows, read as "no
     * tables". A required parameter with no value is an error. */
    if (!v && req && req->t == SWJ_BOOL && req->b) {
        nz_set_err(c, "catalog: query \"%s\" needs the parameter \"%s\"; nothing was sent", key, name);
        return -1;
    }
    /* An empty database name must not mean "the current database". */
    if (v && strcmp(kind, "identifier") == 0 && !*v) {
        nz_set_err(c, "catalog: query \"%s\": the identifier \"%s\" is empty; nothing was sent",
                   key, name);
        return -1;
    }
    if (v && strcmp(kind, "int") == 0) {
        const char *d = v;
        if (*d == '-') d++;
        size_t nd = strspn(d, "0123456789");
        if (!nd || d[nd] || nd > 18) {
            nz_set_err(c, "catalog: query \"%s\": the parameter \"%s\" must be an integer; "
                          "nothing was sent", key, name);
            return -1;
        }
    }
    *out = v;
    return 0;
}

static const sw_json *sw_cq_def(const sw_json *row, const char *name, size_t nlen)
{
    const sw_json *defs = swj_get(row, "params");
    for (int i = 0; defs && defs->t == SWJ_ARR && i < defs->n; i++) {
        const char *dn = sw_cq_str(defs->items[i], "name");
        if (dn && strlen(dn) == nlen && strncmp(dn, name, nlen) == 0) return defs->items[i];
    }
    return NULL;
}

/* Build the SQL of a query row. Pass 1 fills {FROM}, {FROM:_v_view} and
 * {IDENT:name} in ONE scan, so a value that one placeholder put in is never
 * scanned for placeholders again. Pass 2 replaces each :name outside
 * literals, quoted names and :: casts: an int by its digits, every other
 * kind by '?' with the value in vals[]. Returns 0, or -1 with c->err. */
#define SW_CQ_MAX_VALS 16
static int sw_cq_build(smartwire_conn *c, const sw_json *row, const char *const *params,
                       nz_buf *sql, const char **vals, int *nvals,
                       char numbufs[][24], int nnumbufs)
{
    const char *key = sw_cq_str(row, "key"), *tpl = sw_cq_str(row, "sql");
    const sw_json *defs = swj_get(row, "params");
    if (!key || !tpl || !defs || defs->t != SWJ_ARR) {
        nz_set_err(c, "catalog: a query row has no key, sql or params");
        return -1;
    }
    for (int i = 0; params && params[i]; i += 2)
        if (!sw_cq_def(row, params[i], strlen(params[i]))) {
            char shown[64];
            sw_utf8_cut(shown, sizeof shown, params[i]);
            nz_set_err(c, "catalog: query \"%s\" has no parameter \"%s\"; nothing was sent", key, shown);
            return -1;
        }
    /* Check every parameter first, also one that the SQL names later. */
    int nb = 0;
    for (int i = 0; i < defs->n; i++) {
        const char *v;
        char tmp[24];
        if (sw_cq_param(c, key, defs->items[i], params, tmp, sizeof tmp, &v)) return -1;
    }
    nz_buf one = {0};
    int rc = -1;
    for (const char *p = tpl; *p; ) {
        const char *view = NULL, *ident = NULL;
        size_t vlen = 0, ilen = 0, skip = 0;
        if (strncmp(p, "{FROM}", 6) == 0) {
            view = sw_cq_str(row, "view"); vlen = view ? strlen(view) : 0; skip = 6;
            if (!view) { nz_set_err(c, "catalog: query \"%s\" uses {FROM} but has no view", key); goto done; }
        } else if (strncmp(p, "{FROM:_v_", 9) == 0) {
            const char *e = p + 6;
            while (sw_name_char(*e, 0)) e++;
            if (*e == '}') { view = p + 6; vlen = (size_t)(e - view); skip = (size_t)(e - p) + 1; }
        } else if (strncmp(p, "{IDENT:", 7) == 0 && sw_name_char(p[7], 1)) {
            const char *e = p + 7;
            while (sw_name_char(*e, 0)) e++;
            if (*e == '}') { ident = p + 7; ilen = (size_t)(e - ident); skip = (size_t)(e - p) + 1; }
        }
        if (view) {
            const sw_json *dbdef = sw_cq_def(row, "database", 8);
            const char *db = NULL;
            char tmp[24];
            if (dbdef && sw_cq_param(c, key, dbdef, params, tmp, sizeof tmp, &db)) goto done;
            if (db && (sw_put_ident(&one, db) || buf_put(&one, "..", 2))) goto oom;
            if (buf_put(&one, view, vlen)) goto oom;
        } else if (ident) {
            const sw_json *def = sw_cq_def(row, ident, ilen);
            const char *v = NULL;
            char tmp[24];
            if (!def || strcmp(sw_cq_str(def, "kind") ? sw_cq_str(def, "kind") : "", "identifier") != 0) {
                nz_set_err(c, "catalog: query \"%s\": {IDENT:%.*s} needs an identifier parameter",
                           key, (int)ilen, ident);
                goto done;
            }
            if (sw_cq_param(c, key, def, params, tmp, sizeof tmp, &v)) goto done;
            if (!v) {
                nz_set_err(c, "catalog: query \"%s\" needs the identifier \"%.*s\"; nothing was sent",
                           key, (int)ilen, ident);
                goto done;
            }
            if (sw_put_ident(&one, v)) goto oom;
        } else {
            if (buf_putc(&one, *p)) goto oom;
            skip = 1;
        }
        p += skip;
    }
    *nvals = 0;
    for (const char *p = one.p ? one.p : ""; *p; ) {
        if (*p == '\'' || *p == '"') {              /* a literal or a quoted name */
            char qc = *p;
            const char *e = p + 1;
            while (*e) {
                if (*e == qc) { if (e[1] == qc) { e += 2; continue; } break; }
                e++;
            }
            if (*e) e++;
            if (buf_put(sql, p, (size_t)(e - p))) goto oom;
            p = e;
            continue;
        }
        if (*p == ':' && p[1] == ':') {             /* a cast such as '0'::NUMERIC */
            if (buf_put(sql, "::", 2)) goto oom;
            p += 2;
            continue;
        }
        if (*p == ':' && (p[1] == '_' || isalpha((unsigned char)p[1]))) {
            const char *e = p + 1;
            while (*e == '_' || isalnum((unsigned char)*e)) e++;
            const sw_json *def = sw_cq_def(row, p + 1, (size_t)(e - p - 1));
            if (!def) {
                nz_set_err(c, "catalog: query \"%s\" uses :%.*s, which is not in its params",
                           key, (int)(e - p - 1), p + 1);
                goto done;
            }
            const char *v = NULL;
            if (nb >= nnumbufs || *nvals >= SW_CQ_MAX_VALS) {
                nz_set_err(c, "catalog: query \"%s\" has too many parameters", key);
                goto done;
            }
            if (sw_cq_param(c, key, def, params, numbufs[nb], 24, &v)) goto done;
            if (v == numbufs[nb]) nb++;
            const char *kind = sw_cq_str(def, "kind");
            if (v && kind && strcmp(kind, "int") == 0) {
                if (buf_put(sql, v, strlen(v))) goto oom;       /* checked: digits only */
            } else {
                if (buf_putc(sql, '?')) goto oom;
                vals[(*nvals)++] = v;                           /* NULL binds SQL NULL */
            }
            p = e;
            continue;
        }
        if (*p == '?') {
            /* The values go through the '?' API: a '?' of the row itself
             * would take a value that is not its own. */
            nz_set_err(c, "catalog: query \"%s\" holds a '?' in its sql", key);
            goto done;
        }
        if (buf_putc(sql, *p)) goto oom;
        p++;
    }
    rc = 0;
    goto done;
oom:
    nz_set_err(c, "out of memory");
done:
    free(one.p);
    return rc;
}

/* The NPS version of the session, read once with the query 'nps_version'
 * of the file. Returns 0, or -1 with c->err. */
static int sw_cq_version(smartwire_conn *c)
{
    if (c->nps_nver) return 0;
    const sw_json *doc = sw_cq(c);
    if (!doc) return -1;
    const sw_json *row = sw_cq_pick(c, swj_get(doc, "queries"), "key", "nps_version", NULL, 0, "query");
    const char *sql = row ? sw_cq_str(row, "sql") : NULL;
    if (!sql) { if (row) nz_set_err(c, "catalog: the query \"nps_version\" has no sql"); return -1; }
    smartwire_result *r = smartwire_query(c, sql);
    if (!r) return -1;
    int v[SW_VER_MAX], n = 0;
    if (smartwire_nrows(r) == 1 && smartwire_ncols(r) >= 1 && smartwire_value(r, 0, 0))
        n = sw_ver_parse(smartwire_value(r, 0, 0), v);
    if (!n) {
        char shown[128];
        sw_utf8_cut(shown, sizeof shown, smartwire_nrows(r) == 1 && smartwire_value(r, 0, 0)
                                         ? smartwire_value(r, 0, 0) : "(no row)");
        smartwire_result_free(r);
        nz_set_err(c, "catalog: no NPS version in the answer of version(): %s", shown);
        return -1;
    }
    smartwire_result_free(r);
    memcpy(c->nps_ver, v, sizeof(int) * (size_t)n);
    c->nps_nver = n;
    return 0;
}

/* Run one catalog query. The empty_means of the row applies: no row where
 * it is 'not_found' is an error, never an empty result.
 * Returns the result, or NULL with c->err. */
static smartwire_result *sw_cq_run(smartwire_conn *c, const char *key, const char *const *params)
{
    const sw_json *doc = sw_cq(c);
    if (!doc || sw_cq_version(c)) return NULL;
    const sw_json *row = sw_cq_pick(c, swj_get(doc, "queries"), "key", key, c->nps_ver, c->nps_nver, "query");
    if (!row) return NULL;
    nz_buf sql = {0};
    const char *vals[SW_CQ_MAX_VALS];
    char numbufs[SW_CQ_MAX_VALS][24];
    int nvals = 0;
    if (sw_cq_build(c, row, params, &sql, vals, &nvals, numbufs, SW_CQ_MAX_VALS)) { free(sql.p); return NULL; }
    smartwire_result *r = smartwire_query_params(c, sql.p ? sql.p : "", nvals, vals);
    free(sql.p);
    if (!r) {
        /* A failed read is an error with the query named, never an empty list. */
        char was[400];
        sw_utf8_cut(was, sizeof was, c->err);
        nz_set_err(c, "catalog query \"%s\" failed: %s", key, was);
        return NULL;
    }
    const sw_json *cols = swj_get(row, "columns");
    if (cols && cols->t == SWJ_ARR && smartwire_ncols(r) != cols->n) {
        int got = smartwire_ncols(r);
        smartwire_result_free(r);
        nz_set_err(c, "catalog query \"%s\": the server gave %d columns, the catalog file "
                      "lists %d", key, got, cols->n);
        return NULL;
    }
    const char *em = sw_cq_str(row, "empty_means");
    if (smartwire_nrows(r) == 0 && em && strcmp(em, "not_found") == 0) {
        smartwire_result_free(r);
        nz_set_err(c, "catalog query \"%s\" found no row: no such object", key);
        return NULL;
    }
    return r;
}

/* The start of a public catalog call: the same refusals as a query call. */
static int sw_cq_begin(smartwire_conn *c)
{
    if (!c) return -1;
    return sw_begin_call(c, "catalog") ? -1 : 0;
}

/* ---- names (CATALOG-AND-LOAD.md section 5.1) ----
 * A named catalog function reads a name the way an SQL statement reads it:
 * a plain name folds to the case of the server, a name in double quotes
 * keeps its case. The rows of the section identifier_folds hold the rule. */

/* The fold ("upper" or "lower") of the first active row of identifier_folds
 * for the identifier_case of the server. An unknown case is an error, never
 * a guess. NULL with c->err on an error. */
static const char *sw_fold_of(smartwire_conn *c, const sw_json *doc, const char *icase)
{
    const sw_json *rows = swj_get(swj_get(doc, "identifier_folds"), "rows");
    const sw_json *best = NULL;
    double best_order = 0;
    for (int i = 0; rows && rows->t == SWJ_ARR && i < rows->n; i++) {
        const sw_json *row = rows->items[i];
        const char *k = sw_cq_str(row, "identifier_case");
        const sw_json *act = swj_get(row, "is_active"), *ord = swj_get(row, "rule_order");
        if (!k || strcmp(k, icase) != 0 || !act || act->t != SWJ_BOOL || !act->b ||
            !ord || ord->t != SWJ_NUM) continue;
        if (!best || ord->num < best_order) { best = row; best_order = ord->num; }
    }
    char shown[64];
    sw_utf8_cut(shown, sizeof shown, icase);
    if (!best) {
        nz_set_err(c, "catalog: no active identifier_folds row for identifier_case \"%s\"; "
                      "nothing was sent", shown);
        return NULL;
    }
    const char *fold = sw_cq_str(best, "fold");
    if (!fold || (strcmp(fold, "upper") != 0 && strcmp(fold, "lower") != 0)) {
        nz_set_err(c, "catalog: the identifier_folds row \"%s\" has an unknown fold", shown);
        return NULL;
    }
    return fold;
}

/* The fold of the server. The query identifier_case runs once for each
 * connection. NULL with c->err on an error. */
static const char *sw_ident_fold(smartwire_conn *c, const sw_json *doc)
{
    if (c->ident_case[0]) return sw_fold_of(c, doc, c->ident_case);
    const char *qkey = sw_cq_str(swj_get(doc, "identifier_folds"), "query");
    if (!qkey) {
        nz_set_err(c, "catalog: the catalog file has no identifier_folds section");
        return NULL;
    }
    smartwire_result *r = sw_cq_run(c, qkey, NULL);
    if (!r) return NULL;
    const char *v = smartwire_nrows(r) == 1 && smartwire_ncols(r) >= 1 ? smartwire_value(r, 0, 0) : NULL;
    if (!v) {
        int n = smartwire_nrows(r);
        smartwire_result_free(r);
        nz_set_err(c, "catalog: the server gave %d identifier_case rows with a value, not 1", n);
        return NULL;
    }
    const char *fold = sw_fold_of(c, doc, v);       /* an unknown case is an error now */
    if (fold) {
        if (strlen(v) >= sizeof c->ident_case) {
            nz_set_err(c, "catalog: the identifier_case of the server is too long");
            fold = NULL;
        } else {
            memcpy(c->ident_case, v, strlen(v) + 1);
        }
    }
    smartwire_result_free(r);
    return fold;
}

/* One name or LIKE pattern as an SQL statement reads it. *out is a new
 * string. A plain name folds. A name in double quotes keeps its case: the
 * quotes go and "" is one quote; it needs no identifier_case. A name that
 * starts with a double quote must end with one, with every quote inside
 * doubled. Returns 0, or -1 with c->err. */
static int sw_fold_name(smartwire_conn *c, const sw_json *doc, const char *text, char **out)
{
    size_t n = strlen(text);
    if (text[0] == '"') {
        int ok = n >= 2 && text[n - 1] == '"';
        char *o = ok ? malloc(n) : NULL;
        if (ok && !o) { nz_set_err(c, "out of memory"); return -1; }
        size_t k = 0;
        for (size_t i = 1; ok && i + 1 < n; i++) {
            if (text[i] != '"') o[k++] = text[i];
            else if (i + 2 < n && text[i + 1] == '"') { o[k++] = '"'; i++; }   /* "" is one quote */
            else ok = 0;                                                       /* a single quote inside */
        }
        if (!ok) {
            free(o);
            char shown[64];
            sw_utf8_cut(shown, sizeof shown, text);
            nz_set_err(c, "catalog: the quoted name %s is not complete: it must end with a double "
                          "quote and every quote inside must be doubled; nothing was sent", shown);
            return -1;
        }
        o[k] = 0;
        *out = o;
        return 0;
    }
    const char *fold = sw_ident_fold(c, doc);
    if (!fold) return -1;
    char *o = strdup(text);
    if (!o) { nz_set_err(c, "out of memory"); return -1; }
    int up = strcmp(fold, "upper") == 0;
    for (char *q = o; *q; q++)
        if (up ? (*q >= 'a' && *q <= 'z') : (*q >= 'A' && *q <= 'Z')) *q = (char)(*q ^ 0x20);
    *out = o;
    return 0;
}

static int sw_str_in(const sw_json *list, const char *s)
{
    for (int i = 0; list && list->t == SWJ_ARR && i < list->n; i++)
        if (list->items[i]->t == SWJ_STR && strcmp(list->items[i]->s, s) == 0) return 1;
    return 0;
}

static void sw_pairs_free(char **p)
{
    for (size_t i = 0; p && p[i]; i += 2) free(p[i + 1]);
    free(p);
}

/* A copy of a NULL-ended list of name, value pairs. Each value of a name
 * parameter and of a pattern parameter (the lists name_params and
 * pattern_params of identifier_folds) is folded. A number, an object type,
 * the arguments of a procedure and a NULL value stay as they are. The names
 * are borrowed, the values are new strings: free with sw_pairs_free().
 * NULL with c->err on an error. */
static char **sw_fold_params(smartwire_conn *c, const sw_json *doc, const char *const *params)
{
    size_t np = 0;
    while (params && params[np]) np += 2;
    char **out = calloc(np + 1, sizeof *out);
    if (!out) { nz_set_err(c, "out of memory"); return NULL; }
    const sw_json *spec = swj_get(doc, "identifier_folds");
    for (size_t i = 0; i < np; i += 2) {
        out[i] = (char *)params[i];
        const char *v = params[i + 1];
        if (!v) continue;
        int fold = sw_str_in(swj_get(spec, "name_params"), params[i]) ||
                   sw_str_in(swj_get(spec, "pattern_params"), params[i]);
        int bad = 0;
        if (fold) bad = sw_fold_name(c, doc, v, &out[i + 1]);
        else if (!(out[i + 1] = strdup(v))) { nz_set_err(c, "out of memory"); bad = -1; }
        if (bad) {
            /* the entries after this one are still NULL: the list ends here */
            sw_pairs_free(out);
            return NULL;
        }
    }
    return out;
}


/* The start of a catalog call that takes names: refuse like a query call,
 * then fold the names. A plain name needs the identifier_case of the server
 * (one query for each connection). Returns the folded pairs, or NULL with
 * c->err. */
static char **sw_named_begin(smartwire_conn *c, const sw_json **doc, const char *const *params)
{
    if (sw_cq_begin(c)) return NULL;
    *doc = sw_cq(c);
    if (!*doc) return NULL;
    return sw_fold_params(c, *doc, params);
}

/* Run a catalog query for a named function: a plain name folds first. The
 * generic smartwire_catalog_query() does not fold. */
static smartwire_result *sw_cq_named(smartwire_conn *c, const char *key, const char *const *params)
{
    const sw_json *doc;
    char **fp = sw_named_begin(c, &doc, params);
    if (!fp) return NULL;
    smartwire_result *r = sw_cq_run(c, key, (const char *const *)fp);
    sw_pairs_free(fp);
    return r;
}

smartwire_result *smartwire_catalog_query(smartwire_conn *c, const char *key,
                                          const char *const *params)
{
    if (sw_cq_begin(c)) return NULL;
    if (!key) { nz_set_err(c, "catalog: the query key is NULL; nothing was sent"); return NULL; }
    return sw_cq_run(c, key, params);
}

smartwire_result *smartwire_catalog_databases(smartwire_conn *c, const char *database_pattern)
{
    const char *p[] = { "database_pattern", database_pattern, NULL };
    return sw_cq_named(c, "databases", p);
}

static smartwire_result *sw_cq_list(smartwire_conn *c, const char *key, const char *database,
                                    const char *schema_pattern, const char *name_param,
                                    const char *name_pattern)
{
    /* name_param NULL (schemas) ends the list after the schema pattern */
    const char *p[] = { "database", database, "schema_pattern", schema_pattern,
                        name_param, name_pattern, NULL };
    return sw_cq_named(c, key, p);
}

smartwire_result *smartwire_catalog_schemas(smartwire_conn *c, const char *database,
                                            const char *schema_pattern)
{ return sw_cq_list(c, "schemas", database, schema_pattern, NULL, NULL); }
smartwire_result *smartwire_catalog_tables(smartwire_conn *c, const char *database,
                                           const char *schema_pattern, const char *table_pattern)
{ return sw_cq_list(c, "tables", database, schema_pattern, "table_pattern", table_pattern); }
smartwire_result *smartwire_catalog_views(smartwire_conn *c, const char *database,
                                          const char *schema_pattern, const char *view_pattern)
{ return sw_cq_list(c, "views", database, schema_pattern, "view_pattern", view_pattern); }
smartwire_result *smartwire_catalog_procedures(smartwire_conn *c, const char *database,
                                               const char *schema_pattern, const char *procedure_pattern)
{ return sw_cq_list(c, "procedures", database, schema_pattern, "procedure_pattern", procedure_pattern); }
smartwire_result *smartwire_catalog_synonyms(smartwire_conn *c, const char *database,
                                             const char *schema_pattern, const char *synonym_pattern)
{ return sw_cq_list(c, "synonyms", database, schema_pattern, "synonym_pattern", synonym_pattern); }
smartwire_result *smartwire_catalog_sequences(smartwire_conn *c, const char *database,
                                              const char *schema_pattern, const char *sequence_pattern)
{ return sw_cq_list(c, "sequences", database, schema_pattern, "sequence_pattern", sequence_pattern); }

/* (CATALOG-AND-LOAD.md section 3) The lists that the extension adds. */
smartwire_result *smartwire_catalog_plain_views(smartwire_conn *c, const char *database,
                                                const char *schema_pattern, const char *view_pattern)
{ return sw_cq_list(c, "plain_views", database, schema_pattern, "view_pattern", view_pattern); }
smartwire_result *smartwire_catalog_table_sizes(smartwire_conn *c, const char *database,
                                                const char *schema_pattern, const char *table_pattern)
{ return sw_cq_list(c, "table_sizes", database, schema_pattern, "table_pattern", table_pattern); }
smartwire_result *smartwire_catalog_functions(smartwire_conn *c, const char *database,
                                              const char *schema_pattern, const char *function_pattern)
{ return sw_cq_list(c, "functions", database, schema_pattern, "function_pattern", function_pattern); }
smartwire_result *smartwire_catalog_aggregates(smartwire_conn *c, const char *database,
                                               const char *schema_pattern, const char *aggregate_pattern)
{ return sw_cq_list(c, "aggregates", database, schema_pattern, "aggregate_pattern", aggregate_pattern); }

smartwire_result *smartwire_catalog_objects(smartwire_conn *c, const char *database,
                                            const char *schema_pattern, const char *object_pattern,
                                            const char *objtype_pattern)
{
    const char *p[] = { "database", database, "schema_pattern", schema_pattern,
                        "object_pattern", object_pattern, "objtype_pattern", objtype_pattern, NULL };
    return sw_cq_named(c, "objects", p);
}

smartwire_result *smartwire_catalog_sessions(smartwire_conn *c, const char *user_pattern,
                                             const char *database_pattern)
{
    const char *p[] = { "user_pattern", user_pattern, "database_pattern", database_pattern, NULL };
    return sw_cq_named(c, "sessions", p);
}

smartwire_result *smartwire_catalog_running_queries(smartwire_conn *c)
{ return sw_cq_named(c, "running_queries", NULL); }

smartwire_result *smartwire_catalog_query_history(smartwire_conn *c, const char *user_pattern,
                                                  const char *database_pattern)
{
    const char *p[] = { "user_pattern", user_pattern, "database_pattern", database_pattern, NULL };
    return sw_cq_named(c, "query_history", p);
}

smartwire_result *smartwire_catalog_users(smartwire_conn *c, const char *user_pattern)
{
    const char *p[] = { "user_pattern", user_pattern, NULL };
    return sw_cq_named(c, "users", p);
}

smartwire_result *smartwire_catalog_groups(smartwire_conn *c, const char *group_pattern)
{
    const char *p[] = { "group_pattern", group_pattern, NULL };
    return sw_cq_named(c, "groups", p);
}

smartwire_result *smartwire_catalog_group_members(smartwire_conn *c, const char *group_pattern,
                                                  const char *user_pattern)
{
    const char *p[] = { "group_pattern", group_pattern, "user_pattern", user_pattern, NULL };
    return sw_cq_named(c, "group_members", p);
}

smartwire_result *smartwire_catalog_columns(smartwire_conn *c, const char *database,
                                            const char *schema, const char *relation)
{
    const char *p[] = { "database", database, "schema", schema, "relation", relation, NULL };
    return sw_cq_named(c, "columns", p);
}

/* The options of ONE external table. No such external table is an error. */
smartwire_result *smartwire_catalog_external_table(smartwire_conn *c, const char *database,
                                                   const char *schema, const char *relation)
{
    const char *p[] = { "database", database, "schema", schema, "relation", relation, NULL };
    return sw_cq_named(c, "external_table", p);
}

smartwire_result *smartwire_catalog_keys(smartwire_conn *c, const char *kind, const char *database,
                                         const char *schema, const char *relation)
{
    static const struct { const char *kind, *key; } kinds[] = {
        { "primary", "primary_key" }, { "unique", "unique_keys" },
        { "foreign", "foreign_keys" }, { "referencing", "referencing_keys" },
    };
    const char *p[] = { "database", database, "schema", schema, "relation", relation, NULL };
    for (size_t i = 0; kind && i < sizeof kinds / sizeof kinds[0]; i++)
        if (strcmp(kind, kinds[i].kind) == 0) return sw_cq_named(c, kinds[i].key, p);
    if (sw_cq_begin(c)) return NULL;
    nz_set_err(c, "catalog: the key kind must be primary, unique, foreign or referencing; "
                  "nothing was sent");
    return NULL;
}

/* ---- DDL reconstruction ---- */

/* The column of a result by its name, ASCII case-blind (NPS gives the names
 * of unquoted columns in upper case; the file writes them in lower case). */
static int sw_res_col(const smartwire_result *r, const char *name)
{
    for (int i = 0; r && i < r->ncols; i++)
        if (r->names[i] && sw_ascii_ieq(r->names[i], name)) return i;
    return -1;
}

/* 'if': a BOOLEAN test. NULL, '', 'f', 'false', '0' and 'no' are false. */
static int sw_ddl_true(const char *v)
{
    if (!v) return 0;
    while (*v == ' ' || *v == '\t' || *v == '\n' || *v == '\r') v++;
    char t[8];
    size_t n = strlen(v);
    while (n && (v[n - 1] == ' ' || v[n - 1] == '\t' || v[n - 1] == '\n' || v[n - 1] == '\r')) n--;
    if (n >= sizeof t) return 1;
    memcpy(t, v, n); t[n] = 0;
    return !(n == 0 || sw_ascii_ieq(t, "f") || sw_ascii_ieq(t, "false") ||
             sw_ascii_ieq(t, "0") || sw_ascii_ieq(t, "no"));
}
/* 'if_set': a value is there. DEFAULT 0 is set although '0' is not true. */
static int sw_ddl_set(const char *v) { return v && *v; }

typedef struct {
    smartwire_conn *c;
    const char *object;                 /* for the error text */
    const sw_json *clause;              /* its 'parts' */
    const smartwire_result *row_res;    /* the current row, or NULL */
    int row;
    const smartwire_result *obj_res;    /* the object row is row 0 */
    const char *const *params;
    const sw_json *lists;               /* names of the list values */
    char **list_vals;
    int depth;
} sw_ddl_ctx;

static int sw_ddl_fmt(sw_ddl_ctx *x, const char *tpl, nz_buf *out);

/* The value of a field: a list of the group, a part of the clause, the
 * current row, the object row, then the parameters. *val is a new string,
 * or NULL for SQL NULL. *rendered = 1 when the library made the text itself
 * (a list of quoted names, a part whose fields were checked). Returns 0, or -1 with c->err (an unknown field is
 * an error, never an empty text). */
static int sw_ddl_get(sw_ddl_ctx *x, const char *name, char **val, int *rendered)
{
    *val = NULL;
    *rendered = 0;
    for (int i = 0; x->lists && i < x->lists->n; i++)
        if (strcmp(x->lists->keys[i], name) == 0) {
            if (!(*val = strdup(x->list_vals[i]))) goto oom;
            *rendered = 1;
            return 0;
        }
    const sw_json *part = swj_get(swj_get(x->clause, "parts"), name);
    if (part) {
        if (x->depth > 8) { nz_set_err(x->c, "catalog: DDL part \"%s\" refers to itself", name); return -1; }
        int pass = 1;
        const char *f;
        char *fv;
        int unused;
        *rendered = 1;
        if ((f = sw_cq_str(part, "if"))) {
            if (sw_ddl_get(x, f, &fv, &unused)) return -1;
            pass = pass && sw_ddl_true(fv);
            free(fv);
        }
        if ((f = sw_cq_str(part, "if_set"))) {
            if (sw_ddl_get(x, f, &fv, &unused)) return -1;
            pass = pass && sw_ddl_set(fv);
            free(fv);
        }
        const char *tpl = sw_cq_str(part, pass ? "then" : "else");
        nz_buf b = {0};
        x->depth++;
        int rc = sw_ddl_fmt(x, tpl ? tpl : "", &b);
        x->depth--;
        if (rc) { free(b.p); return -1; }
        if (!(*val = b.p ? b.p : strdup(""))) goto oom;
        return 0;
    }
    const smartwire_result *src[2] = { x->row_res, x->obj_res };
    for (int s = 0; s < 2; s++) {
        int col = sw_res_col(src[s], name);
        if (col < 0) continue;
        const char *v = smartwire_value(src[s], s == 0 ? x->row : 0, col);
        if (v && !(*val = strdup(v))) goto oom;
        return 0;
    }
    for (int i = 0; x->params && x->params[i]; i += 2)
        if (strcmp(x->params[i], name) == 0) {
            if (x->params[i + 1] && !(*val = strdup(x->params[i + 1]))) goto oom;
            return 0;
        }
    nz_set_err(x->c, "catalog: DDL field \"%s\" of the %s rule is not in the row, the object "
                     "row or the parameters", name, x->object);
    return -1;
oom:
    nz_set_err(x->c, "out of memory");
    return -1;
}

/* A raw {field} goes into the DDL as SQL text, and the text comes from the
 * catalog: a column default, a view definition, a procedure source. The
 * owner of the object wrote it, and the owner can be another principal than
 * the user who runs the DDL. So the text must not be able to end its
 * statement and start one of its own.
 *   in_proc_body   The text stands between BEGIN_PROC and END_PROC, where
 *                  NPS reads raw text up to END_PROC. The text must not
 *                  hold END_PROC (any case).
 *   else           The text must be whole for the SQL lexer of the library
 *                  (sw_scan_sql): no unterminated literal, quoted name or
 *                  comment, and no ';' outside a literal or a comment. One
 *                  ';' is allowed as the last character when the text ends
 *                  the template (a view definition ends with ';').
 * Returns 0, or -1 with c->err. */
static int sw_ddl_raw_check(sw_ddl_ctx *x, const char *name, const char *v,
                            int in_proc_body, int ends_template)
{
    const char *why = NULL;
    if (in_proc_body) {
        size_t n = strlen(v);
        for (size_t i = 0; i + 8 <= n && !why; i++)
            if (v[i] == 'E' || v[i] == 'e') {
                char w[9];
                memcpy(w, v + i, 8); w[8] = 0;
                if (sw_ascii_ieq(w, "END_PROC")) why = "the text holds END_PROC, which ends the procedure body";
            }
    } else {
        sw_scan sc;
        char keep[sizeof x->c->err];
        memcpy(keep, x->c->err, sizeof keep);
        if (sw_scan_sql(x->c, v, &sc)) {
            why = "the text has a literal, a quoted name or a comment with no end";
        } else {
            size_t n = strlen(v), last = n;
            while (last && (v[last - 1] == ' ' || v[last - 1] == '\t' || v[last - 1] == '\n' || v[last - 1] == '\r')) last--;
            int trailing = sc.nsemi == 1 && last && sc.last_semi == last - 1 && ends_template;
            if (sc.nsemi && !trailing) why = "the text holds a ';' that ends the statement";
            sw_scan_free(&sc);
            /* A "--" comment with no line end would take the DDL text that
             * follows the value. The lexer does not report it. Proof by a
             * second scan: with a quote added, text that is NOT inside such
             * a comment has a literal with no end. */
            char *probe = !why ? malloc(n + 2) : NULL;
            if (!why && !probe) { nz_set_err(x->c, "out of memory"); return -1; }
            if (probe) {
                memcpy(probe, v, n); probe[n] = '\''; probe[n + 1] = 0;
                if (sw_scan_sql(x->c, probe, &sc) == 0) {
                    sw_scan_free(&sc);
                    why = "the text ends inside a \"--\" comment";
                }
                free(probe);
            }
        }
        memcpy(x->c->err, keep, sizeof keep);
    }
    if (!why) return 0;
    nz_set_err(x->c, "no DDL of the %s: the catalog text of \"%s\" is refused: %s. The owner of an "
                     "object writes this text, so the library does not put it into DDL",
               x->object, name, why);
    return -1;
}

/* {field} the raw text, {field:ident} a quoted identifier, {field:literal}
 * a string literal. A NULL field is '' as raw text; as an identifier or a
 * literal it is an error (a name "None" would be wrong DDL). */
static int sw_ddl_fmt(sw_ddl_ctx *x, const char *tpl, nz_buf *out)
{
    for (const char *p = tpl; *p; ) {
        if (*p == '{' && sw_name_char(p[1], 1)) {
            const char *e = p + 1;
            while (sw_name_char(*e, 0)) e++;
            int mode = *e == '}' ? 0 : strncmp(e, ":ident}", 7) == 0 ? 1 :
                       strncmp(e, ":literal}", 9) == 0 ? 2 : -1;
            if (mode >= 0) {
                char name[64];
                size_t nl = (size_t)(e - p - 1);
                if (nl >= sizeof name) { nz_set_err(x->c, "catalog: a DDL field name is too long"); return -1; }
                memcpy(name, p + 1, nl); name[nl] = 0;
                char *v;
                int rendered = 0;
                if (sw_ddl_get(x, name, &v, &rendered)) return -1;
                int rc = 0;
                if (mode == 0 && v && !rendered) {
                    /* between BEGIN_PROC and END_PROC of this template? */
                    const char *bp = strstr(tpl, "BEGIN_PROC");
                    int body = bp && bp < p && strstr(e, "END_PROC") != NULL;
                    if (sw_ddl_raw_check(x, name, v, body, e[1] == 0 && x->depth == 0)) { free(v); return -1; }
                }
                if (mode && !v) {
                    nz_set_err(x->c, "catalog: DDL field \"%s\" of the %s rule is NULL, and the "
                                     "rule needs it as %s", name, x->object,
                               mode == 1 ? "an identifier" : "a literal");
                    return -1;
                }
                if (mode == 1) rc = sw_put_ident(out, v);
                else if (mode == 2) rc = sw_put_param(out, v);
                else if (v) rc = buf_put(out, v, strlen(v));
                free(v);
                if (rc) { nz_set_err(x->c, "out of memory"); return -1; }
                p = e + (mode == 0 ? 1 : mode == 1 ? 7 : 9);
                continue;
            }
        }
        if (buf_putc(out, *p)) { nz_set_err(x->c, "out of memory"); return -1; }
        p++;
    }
    return 0;
}

/* The test of a clause on one row: only the row itself counts. */
static int sw_ddl_row_passes(const sw_json *clause, const smartwire_result *r, int row)
{
    const char *f;
    int col;
    if ((f = sw_cq_str(clause, "if")) &&
        !((col = sw_res_col(r, f)) >= 0 && sw_ddl_true(smartwire_value(r, row, col)))) return 0;
    if ((f = sw_cq_str(clause, "if_set")) &&
        !((col = sw_res_col(r, f)) >= 0 && sw_ddl_set(smartwire_value(r, row, col)))) return 0;
    return 1;
}

#define SW_DDL_MAX_SRC 16

/* The DDL rule of one object kind, checked before anything is sent: the rule
 * is complete, and every parameter in params is one that the rule knows (a
 * wrong name would be dropped in silence and change the lookup). NULL with
 * c->err on an error. */
static const sw_json *sw_ddl_prepare(smartwire_conn *c, const sw_json *doc, const char *object,
                                     const char *const *params)
{
    const sw_json *ddl = swj_get(doc, "ddl");
    const sw_json *obj = sw_cq_pick(c, swj_get(ddl, "objects"), "object", object,
                                    c->nps_ver, c->nps_nver, "DDL object");
    if (!obj) return NULL;
    const char *term = sw_cq_str(ddl, "statement_terminator");
    const sw_json *sources = swj_get(obj, "sources"), *order = swj_get(obj, "clause_order");
    const sw_json *clauses = swj_get(obj, "clauses");
    const char *osrc = sw_cq_str(obj, "object_source");
    if (!term || !*term || !sources || sources->t != SWJ_OBJ || sources->n > SW_DDL_MAX_SRC ||
        !order || order->t != SWJ_ARR || !clauses || !osrc) {
        nz_set_err(c, "catalog: the DDL rule of \"%s\" is not complete", object);
        return NULL;
    }
    for (int i = 0; params && params[i]; i += 2)
        if (!sw_cq_def(obj, params[i], strlen(params[i]))) {
            char shown[64];
            sw_utf8_cut(shown, sizeof shown, params[i]);
            nz_set_err(c, "catalog: the DDL of a %s has no parameter \"%s\"; nothing was sent",
                       object, shown);
            return NULL;
        }
    return obj;
}

/* A result with the one column "DDL". NULL when out of memory. */
static smartwire_result *sw_ddl_result_new(void)
{
    smartwire_result *out = result_new();
    if (!out) return NULL;
    out->names = calloc(1, sizeof(char *));
    out->oids = calloc(1, sizeof(int32_t));
    if (out->names && out->oids && (out->names[0] = strdup("DDL"))) { out->ncols = 1; out->oids[0] = 1043; }
    if (out->ncols != 1) { smartwire_result_free(out); return NULL; }
    return out;
}

/* Add a copy of one statement as the last row of a DDL result. 0, or -1 when out of memory. */
static int sw_ddl_result_add(smartwire_result *out, const char *text, size_t len)
{
    char **row = calloc(1, sizeof(char *));
    size_t *lens = calloc(1, sizeof(size_t));
    char *copy = malloc(len + 1);
    if (!row || !lens || !copy) { free(row); free(lens); free(copy); return -1; }
    memcpy(copy, text, len); copy[len] = 0;
    row[0] = copy; lens[0] = len;
    if (result_add_row(out, row, lens)) { free(row); free(lens); free(copy); return -1; }
    return 0;
}

/* The DDL of one object by its rule `obj` (from sw_ddl_prepare). The names in
 * params are used as they are: the caller folds them. */
static smartwire_result *sw_ddl_render(smartwire_conn *c, const sw_json *doc, const sw_json *obj,
                                       const char *object, const char *const *params)
{
    const sw_json *ddl = swj_get(doc, "ddl");
    const char *term = sw_cq_str(ddl, "statement_terminator");
    const sw_json *sources = swj_get(obj, "sources"), *order = swj_get(obj, "clause_order");
    const sw_json *clauses = swj_get(obj, "clauses");
    const char *osrc = sw_cq_str(obj, "object_source");

    smartwire_result *res[SW_DDL_MAX_SRC] = {0};
    smartwire_result *out = NULL;
    nz_buf *stmts = NULL;
    int nstmts = 0, current = -1, obj_i = -1, ok = 0;
    const sw_json *queries = swj_get(doc, "queries");

    for (int s = 0; s < sources->n; s++) {
        const char *qkey = sources->items[s]->t == SWJ_STR ? sources->items[s]->s : NULL;
        const sw_json *qrow = qkey ? sw_cq_pick(c, queries, "key", qkey, c->nps_ver, c->nps_nver, "query") : NULL;
        if (!qrow) { if (!qkey) nz_set_err(c, "catalog: a DDL source has no query"); goto done; }
        /* each query takes the object parameters that it knows */
        const char *sub[2 * SW_CQ_MAX_VALS + 1];
        int ns = 0;
        for (int i = 0; params && params[i] && ns < 2 * SW_CQ_MAX_VALS; i += 2)
            if (sw_cq_def(qrow, params[i], strlen(params[i]))) { sub[ns++] = params[i]; sub[ns++] = params[i + 1]; }
        sub[ns] = NULL;
        res[s] = sw_cq_run(c, qkey, sub);
        if (!res[s]) {
            char was[400];
            sw_utf8_cut(was, sizeof was, c->err);
            nz_set_err(c, "no DDL of the %s: %s", object, was);
            goto done;
        }
        if (strcmp(sources->keys[s], osrc) == 0) obj_i = s;
    }
    if (obj_i < 0) { nz_set_err(c, "catalog: the DDL rule of \"%s\" has no object source", object); goto done; }
    /* Two object rows must not give the DDL of one of them. */
    if (smartwire_nrows(res[obj_i]) != 1) {
        nz_set_err(c, "no DDL of the %s: %d object rows, not 1", object, smartwire_nrows(res[obj_i]));
        goto done;
    }
    const sw_json *guards = swj_get(obj, "guards");
    for (int g = 0; guards && guards->t == SWJ_ARR && g < guards->n; g++) {
        const char *field = sw_cq_str(guards->items[g], "field");
        const char *reason = sw_cq_str(guards->items[g], "reason");
        const sw_json *in = swj_get(guards->items[g], "in"), *set = swj_get(guards->items[g], "set");
        int col = field ? sw_res_col(res[obj_i], field) : -1;
        const char *v = col >= 0 ? smartwire_value(res[obj_i], 0, col) : NULL;
        int bad = 0;
        if (in && in->t == SWJ_ARR) {
            bad = 1;
            for (int k = 0; v && k < in->n; k++)
                if (in->items[k]->t == SWJ_STR && strcmp(in->items[k]->s, v) == 0) bad = 0;
        }
        if (set && set->t == SWJ_BOOL && set->b && !sw_ddl_set(v)) bad = 1;
        if (bad) {
            char shown[64];
            sw_utf8_cut(shown, sizeof shown, v ? v : "NULL");
            nz_set_err(c, "no DDL of the %s: %s is %s: %s", object, field ? field : "?", shown,
                       reason ? reason : "the rule refuses it");
            goto done;
        }
    }

    for (int ci = 0; ci < order->n; ci++) {
        const char *cname = order->items[ci]->t == SWJ_STR ? order->items[ci]->s : "";
        const sw_json *clause = swj_get(clauses, cname);
        const char *tpl = clause ? sw_cq_str(clause, "template") : NULL;
        if (!tpl) { nz_set_err(c, "catalog: the DDL clause \"%s\" of \"%s\" has no template", cname, object); goto done; }
        const char *srcname = sw_cq_str(clause, "source");
        const smartwire_result *sr = res[obj_i];
        if (srcname) {
            sr = NULL;
            for (int s = 0; s < sources->n; s++) if (strcmp(sources->keys[s], srcname) == 0) sr = res[s];
            if (!sr) { nz_set_err(c, "catalog: the DDL clause \"%s\" names the unknown source \"%s\"", cname, srcname); goto done; }
        }
        const sw_json *ns_j = swj_get(clause, "new_statement");
        int new_stmt = ns_j && ns_j->t == SWJ_BOOL && ns_j->b;
        const char *gb = sw_cq_str(clause, "group_by");
        const sw_json *lists = swj_get(clause, "lists");
        const char *prefix = sw_cq_str(clause, "prefix"), *suffix = sw_cq_str(clause, "suffix");
        const char *sep = sw_cq_str(clause, "separator");
        int nr = smartwire_nrows(sr);
        /* group[i]: -1 = the row does not pass; else the first row of its group */
        int *group = malloc(sizeof(int) * (size_t)(nr ? nr : 1));
        if (!group) { nz_set_err(c, "out of memory"); goto done; }
        int gcol = gb && strcmp(gb, "*") != 0 ? sw_res_col(sr, gb) : -1;
        for (int i = 0; i < nr; i++) {
            group[i] = sw_ddl_row_passes(clause, sr, i) ? i : -1;
            if (group[i] < 0 || !gb) continue;
            for (int k = 0; k < i; k++) {
                if (group[k] != k) continue;
                const char *a = gcol >= 0 ? smartwire_value(sr, k, gcol) : NULL;
                const char *b = gcol >= 0 ? smartwire_value(sr, i, gcol) : NULL;
                if (strcmp(gb, "*") == 0 || (!a && !b) || (a && b && strcmp(a, b) == 0)) { group[i] = k; break; }
            }
        }
        nz_buf text = {0};
        int nitems = 0, failed = 0;
        for (int i = 0; i < nr && !failed; i++) {
            if (group[i] != i) continue;                 /* not the first row of an item */
            sw_ddl_ctx x = { c, object, clause, sr, i, res[obj_i], params, NULL, NULL, 0 };
            char *lv[8] = {0};
            if (gb && lists && lists->t == SWJ_OBJ && lists->n <= 8) {
                for (int l = 0; l < lists->n && !failed; l++) {
                    nz_buf lb = {0};
                    int lcol = lists->items[l]->t == SWJ_STR ? sw_res_col(sr, lists->items[l]->s) : -1;
                    int first = 1;
                    for (int k = i; k < nr && !failed; k++) {
                        if (group[k] != i) continue;
                        const char *v = lcol >= 0 ? smartwire_value(sr, k, lcol) : NULL;
                        if (!v) {
                            nz_set_err(c, "catalog: the list field of the DDL clause \"%s\" is NULL "
                                          "or not in the row", cname);
                            failed = 1;
                        } else if ((!first && buf_put(&lb, ", ", 2)) || sw_put_ident(&lb, v)) {
                            nz_set_err(c, "out of memory");
                            failed = 1;
                        }
                        first = 0;
                    }
                    lv[l] = lb.p ? lb.p : strdup("");
                    if (!lv[l] && !failed) { nz_set_err(c, "out of memory"); failed = 1; }
                }
                x.lists = lists;
                x.list_vals = lv;
            }
            nz_buf item = {0};
            if (!failed && sw_ddl_fmt(&x, tpl, &item)) failed = 1;
            for (int l = 0; l < 8; l++) free(lv[l]);
            if (!failed && srcname && new_stmt) {
                /* each rendered row or group is a statement of its own */
                nz_buf *ns = realloc(stmts, sizeof *ns * (size_t)(nstmts + 1));
                if (!ns) { nz_set_err(c, "out of memory"); failed = 1; }
                else {
                    stmts = ns;
                    memset(&stmts[nstmts], 0, sizeof *stmts);
                    if ((prefix && buf_put(&stmts[nstmts], prefix, strlen(prefix))) ||
                        buf_put(&stmts[nstmts], item.p ? item.p : "", item.len) ||
                        (suffix && buf_put(&stmts[nstmts], suffix, strlen(suffix)))) {
                        nz_set_err(c, "out of memory"); failed = 1;
                    }
                    nstmts++;
                    current = -1;
                }
            } else if (!failed) {
                if ((nitems && sep && buf_put(&text, sep, strlen(sep))) ||
                    buf_put(&text, item.p ? item.p : "", item.len)) {
                    nz_set_err(c, "out of memory"); failed = 1;
                }
            }
            free(item.p);
            nitems++;
        }
        free(group);
        if (failed) { free(text.p); goto done; }
        const char *add = NULL;
        nz_buf whole = {0};
        if (nitems && !(srcname && new_stmt)) {
            if ((prefix && buf_put(&whole, prefix, strlen(prefix))) ||
                buf_put(&whole, text.p ? text.p : "", text.len) ||
                (suffix && buf_put(&whole, suffix, strlen(suffix)))) {
                free(text.p); free(whole.p); nz_set_err(c, "out of memory"); goto done;
            }
            add = whole.p ? whole.p : "";
        } else if (!nitems && srcname && swj_get(clause, "if_empty")) {
            add = sw_cq_str(clause, "if_empty");
        }
        if (add) {
            if (new_stmt || current < 0) {
                nz_buf *ns = realloc(stmts, sizeof *ns * (size_t)(nstmts + 1));
                if (!ns) { free(text.p); free(whole.p); nz_set_err(c, "out of memory"); goto done; }
                stmts = ns;
                memset(&stmts[nstmts], 0, sizeof *stmts);
                current = nstmts++;
            }
            if (buf_put(&stmts[current], add, strlen(add))) {
                free(text.p); free(whole.p); nz_set_err(c, "out of memory"); goto done;
            }
        }
        free(text.p); free(whole.p);
    }
    if (!nstmts) { nz_set_err(c, "no DDL of the %s: the rule rendered no statement", object); goto done; }

    /* One row for each statement, each with the terminator. */
    out = sw_ddl_result_new();
    if (!out) { nz_set_err(c, "out of memory"); goto done; }
    size_t tl = strlen(term);
    for (int i = 0; i < nstmts; i++) {
        nz_buf *b = &stmts[i];
        size_t n = b->len;
        while (n && (b->p[n - 1] == ' ' || b->p[n - 1] == '\t' || b->p[n - 1] == '\n' || b->p[n - 1] == '\r')) n--;
        if (!(n >= tl && memcmp(b->p + n - tl, term, tl) == 0)) {
            while (b->len && b->p[b->len - 1] == '\n') b->p[--b->len] = 0;
            if (buf_put(b, term, tl)) { nz_set_err(c, "out of memory"); goto done; }
        }
        char **row = calloc(1, sizeof(char *));
        size_t *lens = calloc(1, sizeof(size_t));
        if (!row || !lens || result_add_row(out, row, lens)) {
            free(row); free(lens); nz_set_err(c, "out of memory"); goto done;
        }
        row[0] = b->p; lens[0] = b->len;           /* the result owns the text now */
        b->p = NULL;
    }
    c->err[0] = 0;
    ok = 1;
done:
    for (int s = 0; s < SW_DDL_MAX_SRC; s++) smartwire_result_free(res[s]);
    for (int i = 0; i < nstmts; i++) free(stmts[i].p);
    free(stmts);
    if (!ok) { smartwire_result_free(out); out = NULL; }
    return out;
}

smartwire_result *smartwire_catalog_ddl(smartwire_conn *c, const char *object,
                                        const char *const *params)
{
    if (sw_cq_begin(c)) return NULL;
    if (!object) { nz_set_err(c, "catalog: the DDL object kind is NULL; nothing was sent"); return NULL; }
    const sw_json *doc = sw_cq(c);
    if (!doc || sw_cq_version(c)) return NULL;
    /* The kind of the file is lower case; the case of the call does not matter. */
    char kind[48];
    size_t kl = strlen(object);
    if (kl >= sizeof kind) kl = sizeof kind - 1;    /* a longer text is no kind: the pick refuses it */
    for (size_t i = 0; i < kl; i++)
        kind[i] = object[i] >= 'A' && object[i] <= 'Z' ? (char)(object[i] ^ 0x20) : object[i];
    kind[kl] = 0;
    const sw_json *obj = sw_ddl_prepare(c, doc, kind, params);
    if (!obj) return NULL;
    /* The names fold like an SQL statement reads them (section 5.1). The
     * parameter check came first: a refused call sends nothing. */
    char **fp = sw_fold_params(c, doc, params);
    if (!fp) return NULL;
    smartwire_result *r = sw_ddl_render(c, doc, obj, kind, (const char *const *)fp);
    sw_pairs_free(fp);
    return r;
}

/* ---- DDL export of one schema (CATALOG-AND-LOAD.md section 5) ---- */

#define SW_EXP_MAX 16
/* The parameters of one catalog query of the export, as name, value pairs. */
typedef struct {
    const char *kv[2 * SW_EXP_MAX + 1];
    int n;                              /* the pairs */
    char *own[SW_EXP_MAX];              /* the escaped patterns */
    int nown;
    char num[SW_EXP_MAX][24];           /* the numbers of list_values */
} sw_exp_args;

static void sw_exp_args_free(sw_exp_args *a)
{
    for (int i = 0; i < a->nown; i++) free(a->own[i]);
    a->nown = 0;
}

/* The parameters of the list query of an export row, or of the schema_check:
 * the fixed list_values, then the arguments of list_args. An argument that
 * is NULL is not given. A schema that goes to a LIKE parameter is escaped
 * (parameter_contract.like_escape), so that MY_S does not also list the
 * objects of MYXS. Returns 0, or -1 with c->err. */
static int sw_exp_list_params(smartwire_conn *c, const sw_json *doc, const sw_json *row,
                              const char *schema, const char *database, sw_exp_args *a)
{
    memset(a, 0, sizeof *a);
    const char *lq = sw_cq_str(row, "list_query");
    const sw_json *qrow = lq ? sw_cq_pick(c, swj_get(doc, "queries"), "key", lq, c->nps_ver,
                                          c->nps_nver, "query") : NULL;
    if (!qrow) {
        if (!lq) nz_set_err(c, "catalog: a DDL export row has no list_query");
        return -1;
    }
    const sw_json *vals = swj_get(row, "list_values"), *args = swj_get(row, "list_args");
    for (int i = 0; vals && vals->t == SWJ_OBJ && i < vals->n; i++) {
        const sw_json *v = vals->items[i];
        if (a->n >= SW_EXP_MAX) goto toomany;
        if (v->t == SWJ_STR) a->kv[2 * a->n + 1] = v->s;
        else if (v->t == SWJ_NUM) {
            snprintf(a->num[a->n], sizeof a->num[0], "%.0f", v->num);
            a->kv[2 * a->n + 1] = a->num[a->n];
        } else {
            nz_set_err(c, "catalog: list_values \"%s\" of the DDL export is not text or a number",
                       vals->keys[i]);
            return -1;
        }
        a->kv[2 * a->n] = vals->keys[i];
        a->n++;
    }
    const char *esc = sw_cq_str(swj_get(doc, "parameter_contract"), "like_escape");
    for (int i = 0; args && args->t == SWJ_OBJ && i < args->n; i++) {
        const char *arg = args->items[i]->t == SWJ_STR ? args->items[i]->s : "";
        const char *v = strcmp(arg, "schema") == 0 ? schema : strcmp(arg, "database") == 0 ? database : NULL;
        if (strcmp(arg, "schema") && strcmp(arg, "database")) {
            nz_set_err(c, "catalog: list_args \"%s\" of the DDL export names the unknown argument "
                          "\"%s\"", args->keys[i], arg);
            return -1;
        }
        if (!v) continue;
        if (a->n >= SW_EXP_MAX) goto toomany;
        const sw_json *def = sw_cq_def(qrow, args->keys[i], strlen(args->keys[i]));
        const char *dk = def ? sw_cq_str(def, "kind") : NULL;
        if (!dk) {
            nz_set_err(c, "catalog: list_args \"%s\" of the DDL export is not a parameter of the "
                          "query \"%s\"", args->keys[i], lq);
            return -1;
        }
        if (strcmp(dk, "like") == 0) {
            if (!esc || strlen(esc) != 1) {
                nz_set_err(c, "catalog: parameter_contract.like_escape is not one character");
                return -1;
            }
            size_t n = strlen(v);
            char *e = malloc(2 * n + 1), *w = e;
            if (!e) { nz_set_err(c, "out of memory"); return -1; }
            for (const char *q = v; *q; q++) {
                if (*q == '_' || *q == '%' || *q == esc[0]) *w++ = esc[0];
                *w++ = *q;
            }
            *w = 0;
            a->own[a->nown++] = e;
            v = e;
        }
        a->kv[2 * a->n] = args->keys[i];
        a->kv[2 * a->n + 1] = v;
        a->n++;
    }
    a->kv[2 * a->n] = NULL;
    return 0;
toomany:
    nz_set_err(c, "catalog: the DDL export row for \"%s\" has too many parameters", lq);
    return -1;
}

/* Two values of a sort_field: numbers by value (OBJID), else by text. NULL first. */
static int sw_exp_cmp(const char *a, const char *b)
{
    if (!a || !b) return a ? 1 : b ? -1 : 0;
    char *ea, *eb;
    long long x = strtoll(a, &ea, 10), y = strtoll(b, &eb, 10);
    if (*a && !*ea && *b && !*eb) return x < y ? -1 : x > y;
    return strcmp(a, b);
}

/* The rows of ddl.export.order that apply on the server version, in
 * rule_order, limited to the kinds in `objects` (a NULL-ended list, or NULL
 * for every kind). An empty list is a caller error, not an empty schema. A
 * kind with no row is an error: the export must not leave a kind out in
 * silence. On success *sel is a new array of *nsel rows. */
static int sw_exp_rows(smartwire_conn *c, const sw_json *order, const char *const *objects,
                       const sw_json ***sel, int *nsel)
{
    if (objects && !objects[0]) {
        nz_set_err(c, "catalog: objects is empty: give at least one DDL kind, or NULL for every "
                      "kind; nothing was sent");
        return -1;
    }
    const sw_json **rows = calloc((size_t)(order->n ? order->n : 1), sizeof *rows);
    if (!rows) { nz_set_err(c, "out of memory"); return -1; }
    int n = 0;
    for (int i = 0; i < order->n; i++)
        if (sw_row_applies(order->items[i], c->nps_ver, c->nps_nver)) {
            /* an insertion sort by rule_order: stable, and the list is short */
            const sw_json *row = order->items[i];
            int k = n++;
            while (k > 0 && swj_get(rows[k - 1], "rule_order")->num > swj_get(row, "rule_order")->num) {
                rows[k] = rows[k - 1];
                k--;
            }
            rows[k] = row;
        }
    if (objects) {
        char missing[200] = "";
        for (int o = 0; objects[o]; o++) {
            int found = 0;
            for (int i = 0; i < n && !found; i++) {
                const char *kind = sw_cq_str(rows[i], "object");
                found = kind && sw_ascii_ieq(kind, objects[o]);
            }
            if (!found) {
                char shown[48];
                sw_utf8_cut(shown, sizeof shown, objects[o]);
                size_t l = strlen(missing);
                snprintf(missing + l, sizeof missing - l, "%s%s", l ? ", " : "", shown);
            }
        }
        if (missing[0]) {
            free(rows);
            nz_set_err(c, "catalog: the DDL export has no active row for %s on this NPS version; "
                          "nothing was sent", missing);
            return -1;
        }
        int m = 0;
        for (int i = 0; i < n; i++) {
            const char *kind = sw_cq_str(rows[i], "object");
            for (int o = 0; kind && objects[o]; o++)
                if (sw_ascii_ieq(kind, objects[o])) { rows[m++] = rows[i]; break; }
        }
        n = m;
    }
    *sel = rows;
    *nsel = n;
    return 0;
}

smartwire_result *smartwire_catalog_export_ddl(smartwire_conn *c, const char *database,
                                               const char *schema, const char *const *objects)
{
    if (sw_cq_begin(c)) return NULL;
    if (!schema || !*schema) {
        nz_set_err(c, "catalog: the DDL export needs a schema name; nothing was sent");
        return NULL;
    }
    const sw_json *doc = sw_cq(c);
    if (!doc || sw_cq_version(c)) return NULL;
    const sw_json *exp_sec = swj_get(swj_get(doc, "ddl"), "export");
    const sw_json *order = swj_get(exp_sec, "order"), *check = swj_get(exp_sec, "schema_check");
    if (!order || order->t != SWJ_ARR) { nz_set_err(c, "catalog: the catalog file has no ddl.export order"); return NULL; }
    if (!check || check->t != SWJ_OBJ) { nz_set_err(c, "catalog: the catalog file has no ddl.export schema_check"); return NULL; }
    const sw_json **sel = NULL;
    int nsel = 0;
    if (sw_exp_rows(c, order, objects, &sel, &nsel)) return NULL;

    smartwire_result *out = NULL, *found = NULL, *listed = NULL;
    char **names = NULL;
    sw_exp_args a = {0};
    int ok = 0;
    const char *const pn[] = { "database", database, "schema", schema, NULL };
    names = sw_fold_params(c, doc, pn);         /* names[1] database, names[3] schema */
    if (!names) goto done;
    const char *dbname = names[1], *scname = names[3];

    out = sw_ddl_result_new();
    if (!out) { nz_set_err(c, "out of memory"); goto done; }

    /* The list query matches with LIKE, and the check needs the exact name,
     * so that an empty export never stands for a schema that is not there. */
    if (sw_exp_list_params(c, doc, check, scname, dbname, &a)) goto done;
    found = sw_cq_run(c, sw_cq_str(check, "list_query"), a.kv);
    sw_exp_args_free(&a);
    if (!found) goto done;
    const char *mf = sw_cq_str(check, "match_field");
    int mcol = mf ? sw_res_col(found, mf) : -1;
    if (mcol < 0) { nz_set_err(c, "catalog: the DDL export schema_check has no match_field in the list"); goto done; }
    int hit = 0;
    for (int i = 0; i < smartwire_nrows(found) && !hit; i++) {
        const char *v = smartwire_value(found, i, mcol);
        hit = v && strcmp(v, scname) == 0;
    }
    if (!hit) {
        char shown[64], shown_db[64];
        sw_utf8_cut(shown, sizeof shown, scname);
        sw_utf8_cut(shown_db, sizeof shown_db, dbname ? dbname : "");
        nz_set_err(c, "catalog: the DDL export found no schema \"%s\"%s%s%s: no such schema (NPS keeps "
                      "names in upper case unless they were quoted)", shown,
                   dbname ? " in database \"" : "", shown_db, dbname ? "\"" : "");
        goto done;
    }
    smartwire_result_free(found); found = NULL;

    for (int s = 0; s < nsel; s++) {
        const sw_json *row = sel[s];
        const char *kind = sw_cq_str(row, "object"), *sort = sw_cq_str(row, "sort_field");
        const sw_json *dp = swj_get(row, "ddl_params");
        if (!kind || !dp || dp->t != SWJ_OBJ || dp->n > SW_EXP_MAX) {
            nz_set_err(c, "catalog: a DDL export row has no object or no ddl_params");
            goto done;
        }
        if (sw_exp_list_params(c, doc, row, scname, dbname, &a)) goto done;
        listed = sw_cq_run(c, sw_cq_str(row, "list_query"), a.kv);
        sw_exp_args_free(&a);
        if (!listed) goto done;
        int nr = smartwire_nrows(listed);
        int *idx = malloc(sizeof(int) * (size_t)(nr ? nr : 1));
        if (!idx) { nz_set_err(c, "out of memory"); goto done; }
        int scol = sort ? sw_res_col(listed, sort) : -1;
        if (sort && scol < 0) {
            free(idx);
            nz_set_err(c, "catalog: the DDL export sort_field \"%s\" is not a column of the list", sort);
            goto done;
        }
        for (int i = 0; i < nr; i++) {
            /* a stable insertion sort: equal values keep the order of the list */
            int k = i;
            while (scol >= 0 && k > 0 &&
                   sw_exp_cmp(smartwire_value(listed, idx[k - 1], scol), smartwire_value(listed, i, scol)) > 0) {
                idx[k] = idx[k - 1];
                k--;
            }
            idx[k] = i;
        }
        for (int q = 0; q < nr; q++) {
            const char *kv[2 * SW_EXP_MAX + 1];
            int nk = 0;
            for (int d = 0; d < dp->n; d++) {
                int col = dp->items[d]->t == SWJ_STR ? sw_res_col(listed, dp->items[d]->s) : -1;
                if (col < 0) {
                    free(idx);
                    nz_set_err(c, "catalog: the DDL export row for \"%s\" names a column that the "
                                  "list does not hold", kind);
                    goto done;
                }
                kv[nk++] = dp->keys[d];
                kv[nk++] = smartwire_value(listed, idx[q], col);
            }
            kv[nk] = NULL;
            smartwire_result *one = NULL;
            const sw_json *obj = sw_ddl_prepare(c, doc, kind, kv);
            if (obj) one = sw_ddl_render(c, doc, obj, kind, kv);
            if (!one) {
                /* A refused or vanished object stops the export and names the
                 * object: a skip would give a schema with a hole. */
                char was[400], what[200] = "";
                sw_utf8_cut(was, sizeof was, c->err);
                for (int d = 0; d < nk; d += 2) {
                    size_t l = strlen(what);
                    if (l + 2 >= sizeof what) break;
                    snprintf(what + l, sizeof what - l, "%s%s=%s", l ? ", " : "", kv[d], kv[d + 1] ? kv[d + 1] : "NULL");
                }
                free(idx);
                nz_set_err(c, "DDL export of %s (%s): %s", kind, what, was);
                goto done;
            }
            for (int i = 0; i < smartwire_nrows(one); i++)
                if (sw_ddl_result_add(out, smartwire_value(one, i, 0), (size_t)smartwire_value_len(one, i, 0))) {
                    smartwire_result_free(one);
                    free(idx);
                    nz_set_err(c, "out of memory");
                    goto done;
                }
            smartwire_result_free(one);
        }
        free(idx);
        smartwire_result_free(listed); listed = NULL;
    }
    c->err[0] = 0;
    ok = 1;
done:
    sw_exp_args_free(&a);
    smartwire_result_free(found);
    smartwire_result_free(listed);
    sw_pairs_free(names);
    free(sel);
    if (!ok) { smartwire_result_free(out); out = NULL; }
    return out;
}

/* See smartwire.h — deliberately a function, not a macro, so it survives into
 * the built library and can be probed after installation. */
const char *smartwire_libversion(void) { return SMARTWIRE_VERSION; }

/* ---- (B2) load guard ----------------------------------------------------- */

int smartwire_load_guard_begin(smartwire_conn *c, const char *file, const char *workdir)
{
    if (!c) return -1;
    if (!file || !*file || !workdir || !*workdir) {
        nz_set_err(c, "load guard: file and work directory are required");
        return -1;
    }
    if (c->guard_file) {
        nz_set_err(c, "load guard: a guard is set already");
        return -1;
    }
    struct stat st, sd;
    if (lstat(file, &st) != 0 || !S_ISREG(st.st_mode)) {
        nz_set_err(c, "load guard: the load file is not a regular file");
        return -1;
    }
    if (stat(workdir, &sd) != 0 || !S_ISDIR(sd.st_mode)) {
        nz_set_err(c, "load guard: the work directory is not a directory");
        return -1;
    }
    char *f = strdup(file), *d = strdup(workdir);
    if (!f || !d) { free(f); free(d); nz_set_err(c, "out of memory"); return -1; }
    c->guard_file = f;
    c->guard_dir = d;
    c->guard_dev = st.st_dev;
    c->guard_ino = st.st_ino;
    c->guard_served = 0;
    return 0;
}

int smartwire_load_guard_end(smartwire_conn *c)
{
    if (!c || !c->guard_file) return -1;
    int served = c->guard_served;
    free(c->guard_file); free(c->guard_dir);
    c->guard_file = c->guard_dir = NULL;
    c->guard_served = 0;
    return served;
}
