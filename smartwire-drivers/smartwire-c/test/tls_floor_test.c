/*
 * Regression test for #179: the TLS floor is TLS 1.2 and OpenSSL security
 * level 1 (it was TLS 1.0 and level 0).
 *
 * Measured on both lab appliances: neither needs TLS 1.0/1.1 or level 0, and
 * both refuse TLS 1.0 and 1.1. The stock NPS 7.x certificate is RSA 1024 with
 * an MD5 signature; level 1 still accepts it, with ssl_verify "none" and with
 * the certificate pinned (ssl_verify "ca").
 *
 * Unity build (#include the .c) WITH TLS. The fake appliance is in
 * fake_tls_appliance.h.
 */
#define _GNU_SOURCE
#include "../src/smartwire.c"
#include "fake_tls_appliance.h"

static int failures;

#define CHECK(cond, ...) do { if (cond) { printf("ok   "); printf(__VA_ARGS__); printf("\n"); } \
    else { failures++; fprintf(stderr, "FAIL "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); } } while (0)

static const char *PIN = "build/tls_floor_pin.pem";

typedef struct { int connected; char err[256]; char protocol[32]; fake_report rep; } run_result;

static run_result run(fake_cfg cfg, const char *verify)
{
    run_result r; memset(&r, 0, sizeof r);
    cfg.cert_pem = PIN;
    fake_srv s;
    fake_start(&s, &cfg);
    smartwire_opts o; memset(&o, 0, sizeof o);
    o.host = "127.0.0.1"; o.port = s.port; o.database = "DB";
    o.user = "floor179"; o.password = "S3cretDummy";
    o.security_level = 3;
    if (verify) { o.ssl_verify = verify; o.ssl_root_cert = PIN; }
    smartwire_conn *c = smartwire_connect_opts(&o, r.err, sizeof r.err);
    r.connected = c != NULL;
    if (c) {
        const char *p = smartwire_tls_protocol(c);
        snprintf(r.protocol, sizeof r.protocol, "%s", p ? p : "(null)");
    }
    smartwire_close(c);
    r.rep = fake_finish(&s);
    return r;
}

int main(void)
{
    signal(SIGPIPE, SIG_IGN);
    run_result r;
    /* static RSA key exchange: TLS 1.0 needs no server signature then, so the
     * fake server works under a crypto policy that bans SHA-1 signatures */
    const char *ALL0 = "AES256-SHA:@SECLEVEL=0";

    /* 1. TLS 1.0 and 1.1 servers are refused, and get no authentication.
     * The 256-byte err (the size in older examples) must still hold the
     * server-side fix (enable_tls_v12). */
    r = run((fake_cfg){ 1, TLS1_VERSION, TLS1_VERSION, ALL0, 2048, NULL, NULL }, NULL);
    CHECK(!r.connected && strstr(r.err, "TLS handshake failed") &&
          strstr(r.err, "enable_tls_v12") && r.rep.bytes == 0,
          "TLS 1.0-only server refused, nothing sent (connected=%d bytes=%ld err=[%.160s])",
          r.connected, r.rep.bytes, r.err);
    r = run((fake_cfg){ 1, TLS1_1_VERSION, TLS1_1_VERSION, ALL0, 2048, NULL, NULL }, NULL);
    CHECK(!r.connected && strstr(r.err, "TLS handshake failed") &&
          strstr(r.err, "enable_tls_v12") && r.rep.bytes == 0,
          "TLS 1.1-only server refused, nothing sent (connected=%d bytes=%ld err=[%.160s])",
          r.connected, r.rep.bytes, r.err);

    /* 1b. (#179 review) a server that answers 'S' and then sends non-TLS
     * bytes (here an NPS error frame in cleartext; also a proxy or the wrong
     * port) is not an old TLS version: OpenSSL reports "wrong version number"
     * or "record layer failure". The error must say so, and must NOT send the
     * caller to enable_tls_v12. The text must fit the 256-byte err. (The
     * server does count bytes here: the client's TLS ClientHello.) */
    fake_raw_after_s = "EFATAL:  no pg_hba.conf entry for host\n";
    r = run((fake_cfg){ 1, TLS1_2_VERSION, TLS1_2_VERSION, NULL, 2048, NULL, NULL }, NULL);
    fake_raw_after_s = NULL;
    CHECK(!r.connected && strstr(r.err, "TLS handshake failed") &&
          strstr(r.err, "non-TLS bytes after accepting TLS; check the host and port") &&
          !strstr(r.err, "enable_tls_v12"),
          "non-TLS bytes after 'S': named as such, no enable_tls_v12 text "
          "(connected=%d err=[%.200s])", r.connected, r.err);

    /* 2. security level 1: a verified certificate with an RSA key below 1024
     * bits is refused, even when it is pinned. (With ssl_verify "none" the
     * certificate is not checked at all, at any level.) */
    r = run((fake_cfg){ 1, TLS1_2_VERSION, TLS1_2_VERSION, "AES256-SHA256:@SECLEVEL=0",
                        768, NULL, NULL }, "ca");
    CHECK(!r.connected && r.rep.bytes == 0,
          "pinned RSA-768 certificate refused at security level 1 (connected=%d err=[%.160s])",
          r.connected, r.err);

    /* 3. the stock NPS 7.x certificate shape still works: RSA 1024, MD5 */
    fake_cfg stock = { 1, TLS1_2_VERSION, TLS1_2_VERSION, "AES256-SHA256:@SECLEVEL=0",
                       1024, NULL, NULL };
    stock.md = EVP_md5();
    r = run(stock, NULL);
    CHECK(r.connected && strcmp(r.protocol, "TLSv1.2") == 0,
          "stock RSA-1024/MD5 certificate, ssl_verify none: connects (%s err=[%s])",
          r.protocol, r.err);
    r = run(stock, "ca");
    CHECK(r.connected, "stock RSA-1024/MD5 certificate, pinned, ssl_verify ca: connects (err=[%s])",
          r.err);
    stock.ciphers = "ECDHE-RSA-AES256-GCM-SHA384:@SECLEVEL=0";
    r = run(stock, "ca");
    CHECK(r.connected, "stock certificate with ECDHE, pinned, ssl_verify ca: connects (err=[%s])",
          r.err);

    /* 4. the appliance shapes measured live */
    r = run((fake_cfg){ 1, TLS1_2_VERSION, TLS1_2_VERSION, "AES256-SHA256", 2048, NULL, NULL }, "ca");
    CHECK(r.connected, "NPS 7.2 shape (TLS 1.2 AES256-SHA256), pinned: connects (err=[%s])", r.err);
    r = run((fake_cfg){ 1, TLS1_2_VERSION, TLS1_2_VERSION, "ECDHE-RSA-AES256-GCM-SHA384",
                        2048, NULL, NULL }, "ca");
    CHECK(r.connected, "NPS 11.2 shape (TLS 1.2 ECDHE), pinned: connects (err=[%s])", r.err);

    if (failures) { fprintf(stderr, "tls_floor_test: %d FAILED\n", failures); return 1; }
    printf("tls_floor_test: all ok\n");
    return 0;
}
