/* rstls: one blocking TLS connection on BearSSL (TLS 1.2 and 1.3), client
 * or server.
 *
 * Everything lives in one rs_tls object that is allocated once and reused for
 * every connection, so the memory of the TLS part is fixed: the record buffer,
 * the client or server context, the X.509 context, one trust anchor and a
 * certificate chain of at most RS_MAXCHAIN certificates (ours first, then the
 * intermediate CAs) with the EC key of the first (our identity, used in both
 * roles). A server
 * asks for a client certificate and refuses a client without one that chains
 * to the trust anchor (mutual TLS). DER input only; the Nim side turns PEM
 * into DER.
 */
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include "bearssl.h"

/* Longest chain we send: our certificate and up to 3 intermediate CAs. */
#define RS_MAXCHAIN 4

#ifndef RS_BIDI
#define RS_BIDI 1
#endif
#if RS_BIDI
#define RS_IOBUF BR_SSL_BUFSIZE_BIDI
#else
#define RS_IOBUF BR_SSL_BUFSIZE_MONO
#endif

typedef struct {
    union {
        br_ssl_client_context cc;
        br_ssl_server_context sc;
    } u;
    br_ssl_engine_context *eng;
    br_x509_minimal_context xc;
    br_sslio_context ioc;
    br_x509_trust_anchor ta;
    br_name_element cn_elt;      /* the client certificate's common name */
    char cn[64];
    br_x509_certificate chain[RS_MAXCHAIN];
    int n_chain;
    br_ec_private_key key;
    int fd;
    int have_identity;
    char err[96];
    unsigned char iobuf[RS_IOBUF];
} rs_tls;

typedef struct {
    unsigned char *buf;
    size_t len, cap;
} growbuf;

static void grow_append(void *ctx, const void *data, size_t len) {
    growbuf *g = ctx;
    if (g->len + len > g->cap) {
        size_t cap = g->cap ? g->cap * 2 : 128;
        while (cap < g->len + len) cap *= 2;
        unsigned char *n = realloc(g->buf, cap);
        if (n == NULL) return;
        g->buf = n;
        g->cap = cap;
    }
    memcpy(g->buf + g->len, data, len);
    g->len += len;
}

static unsigned char *dup_bytes(const unsigned char *src, size_t len) {
    unsigned char *p = malloc(len ? len : 1);
    if (p != NULL) memcpy(p, src, len);
    return p;
}

/* init_full lists TLS 1.2 suites only; a TLS 1.3 offer needs the 1.3
 * suites in the list, or the server answers handshake_failure. */
static const uint16_t suites[] = {
    BR_TLS13_AES_128_GCM_SHA256,
    BR_TLS13_CHACHA20_POLY1305_SHA256,
    BR_TLS13_AES_256_GCM_SHA384,
    BR_TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256,
    BR_TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,
    BR_TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256,
    BR_TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256,
    BR_TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,
    BR_TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,
};

rs_tls *rs_tls_new(void) {
    rs_tls *t = calloc(1, sizeof *t);
    if (t != NULL) t->fd = -1;
    return t;
}

size_t rs_tls_size(void) { return sizeof(rs_tls); }

const char *rs_tls_error(rs_tls *t) { return t->err; }

/* Trust anchor from one CA certificate (DER). 0 on success. */
int rs_tls_set_ca(rs_tls *t, const unsigned char *der, size_t len) {
    br_x509_decoder_context dc;
    growbuf dn = {0};
    br_x509_decoder_init(&dc, grow_append, &dn);
    br_x509_decoder_push(&dc, der, len);
    br_x509_pkey *pk = br_x509_decoder_get_pkey(&dc);
    if (pk == NULL || dn.buf == NULL) {
        strcpy(t->err, "CA certificate does not decode");
        free(dn.buf);
        return -1;
    }
    t->ta.dn.data = dn.buf;
    t->ta.dn.len = dn.len;
    t->ta.flags = br_x509_decoder_isCA(&dc) ? BR_X509_TA_CA : 0;
    t->ta.pkey.key_type = pk->key_type;
    if (pk->key_type == BR_KEYTYPE_EC) {
        t->ta.pkey.key.ec.curve = pk->key.ec.curve;
        t->ta.pkey.key.ec.q = dup_bytes(pk->key.ec.q, pk->key.ec.qlen);
        t->ta.pkey.key.ec.qlen = pk->key.ec.qlen;
    } else if (pk->key_type == BR_KEYTYPE_RSA) {
        t->ta.pkey.key.rsa.n = dup_bytes(pk->key.rsa.n, pk->key.rsa.nlen);
        t->ta.pkey.key.rsa.nlen = pk->key.rsa.nlen;
        t->ta.pkey.key.rsa.e = dup_bytes(pk->key.rsa.e, pk->key.rsa.elen);
        t->ta.pkey.key.rsa.elen = pk->key.rsa.elen;
    } else {
        strcpy(t->err, "CA key type is not EC or RSA");
        return -1;
    }
    return 0;
}

/* Our certificate (DER) and its EC private key (DER, SEC1 or PKCS#8). The
 * certificate is the first of the chain that is sent; rs_tls_add_chain adds the
 * intermediate CAs after it. */
int rs_tls_set_identity(rs_tls *t, const unsigned char *cert, size_t certLen,
                        const unsigned char *key, size_t keyLen) {
    br_skey_decoder_context kc;
    br_skey_decoder_init(&kc);
    br_skey_decoder_push(&kc, key, keyLen);
    if (br_skey_decoder_last_error(&kc) != 0) {
        strcpy(t->err, "client key does not decode");
        return -1;
    }
    const br_ec_private_key *ek = br_skey_decoder_get_ec(&kc);
    if (ek == NULL) {
        strcpy(t->err, "client key is not an EC key");
        return -1;
    }
    t->key.curve = ek->curve;
    t->key.x = dup_bytes(ek->x, ek->xlen);
    t->key.xlen = ek->xlen;
    t->chain[0].data = dup_bytes(cert, certLen);
    t->chain[0].data_len = certLen;
    t->n_chain = 1;
    t->have_identity = 1;
    return 0;
}

/* One more certificate (DER) for the chain that is sent, after the ones
 * already there: an intermediate CA, the one that signed the previous one. The
 * trust anchor (rs_tls_set_ca) is the CA that signed the last of them, or the
 * root. 0 on success. */
int rs_tls_add_chain(rs_tls *t, const unsigned char *cert, size_t certLen) {
    if (!t->have_identity) {
        strcpy(t->err, "chain certificate before the identity");
        return -1;
    }
    if (t->n_chain >= RS_MAXCHAIN) {
        strcpy(t->err, "certificate chain is longer than 4 certificates");
        return -1;
    }
    t->chain[t->n_chain].data = dup_bytes(cert, certLen);
    t->chain[t->n_chain].data_len = certLen;
    t->n_chain++;
    return 0;
}

static int low_read(void *ctx, unsigned char *buf, size_t len) {
    int fd = *(int *)ctx;
    for (;;) {
        ssize_t n = recv(fd, buf, len, 0);
        if (n > 0) return (int)n;
        if (n < 0 && errno == EINTR) continue;
        return -1;
    }
}

static int low_write(void *ctx, const unsigned char *buf, size_t len) {
    int fd = *(int *)ctx;
    for (;;) {
        ssize_t n = send(fd, buf, len, MSG_NOSIGNAL);
        if (n > 0) return (int)n;
        if (n < 0 && errno == EINTR) continue;
        return -1;
    }
}

/* Start a session on a connected socket. serverName is checked against the
 * server certificate (DNS names only in BearSSL). 0 on success. */
int rs_tls_start(rs_tls *t, int fd, const char *serverName) {
    t->fd = fd;
    t->err[0] = 0;
    t->eng = &t->u.cc.eng;
    br_ssl_client_init_full(&t->u.cc, &t->xc, &t->ta, 1);
    br_ssl_engine_set_suites(t->eng, suites, sizeof suites / sizeof suites[0]);
    br_ssl_engine_set_versions(t->eng, BR_TLS12, BR_TLS13);
    br_ssl_engine_set_buffer(t->eng, t->iobuf, sizeof t->iobuf, RS_BIDI);
    if (t->have_identity) {
        br_ssl_client_set_single_ec(&t->u.cc, t->chain, t->n_chain, &t->key,
                                    BR_KEYTYPE_SIGN, BR_KEYTYPE_EC,
                                    br_ec_get_default(),
                                    br_ecdsa_sign_asn1_get_default());
    }
    if (!br_ssl_client_reset(&t->u.cc, serverName, 0)) {
        strcpy(t->err, "client reset failed");
        return -1;
    }
    br_sslio_init(&t->ioc, t->eng, low_read, &t->fd, low_write, &t->fd);
    return 0;
}

/* Start a server session on an accepted socket: our certificate and key
 * (rs_tls_set_identity) and a required client certificate that chains to the
 * trust anchor (rs_tls_set_ca). 0 on success. */
int rs_tls_accept(rs_tls *t, int fd) {
    if (!t->have_identity) {
        strcpy(t->err, "server needs a certificate and key");
        return -1;
    }
    t->fd = fd;
    t->err[0] = 0;
    t->eng = &t->u.sc.eng;
    br_ssl_server_init_full_ec(&t->u.sc, t->chain, t->n_chain, BR_KEYTYPE_EC, &t->key);
    br_ssl_engine_set_suites(t->eng, suites, sizeof suites / sizeof suites[0]);
    br_ssl_engine_set_versions(t->eng, BR_TLS12, BR_TLS13);
    br_ssl_engine_set_buffer(t->eng, t->iobuf, sizeof t->iobuf, RS_BIDI);
    /* client certificates: validated against our one trust anchor */
    br_x509_minimal_init_full(&t->xc, &t->ta, 1);
    br_ssl_engine_set_x509(t->eng, &t->xc.vtable);
    t->cn_elt.oid = (const unsigned char *)"\x03\x55\x04\x03";   /* id-at-commonName */
    t->cn_elt.buf = t->cn;
    t->cn_elt.len = sizeof t->cn;
    t->cn_elt.status = 0;
    br_x509_minimal_set_name_elements(&t->xc, &t->cn_elt, 1);
    br_ssl_server_set_trust_anchor_names_alt(&t->u.sc, &t->ta, 1);
    /* the "full" server profiles install no signature verifiers; the
     * client's CertificateVerify needs them */
    br_ssl_engine_set_default_rsavrfy(t->eng);
    br_ssl_engine_set_ecdsa(t->eng, br_ecdsa_vrfy_asn1_get_default());
    if (!br_ssl_server_reset(&t->u.sc)) {
        strcpy(t->err, "server reset failed");
        return -1;
    }
    br_sslio_init(&t->ioc, t->eng, low_read, &t->fd, low_write, &t->fd);
    return 0;
}

/* After a server handshake: 1 when the client presented a certificate that
 * the X.509 engine accepted. Forces the handshake to finish first. */
int rs_tls_peer_verified(rs_tls *t) {
    if (br_sslio_flush(&t->ioc) < 0) return 0;
    if (br_ssl_engine_current_state(t->eng) == BR_SSL_CLOSED) return 0;
    const br_x509_class *const *x = &t->xc.vtable;
    unsigned usages = 0;
    const br_x509_pkey *pk = (*x)->get_pkey(x, &usages);
    return pk != NULL;
}

/* After rs_tls_peer_verified: the common name of the client certificate
 * copied to out (NUL ended, at most cap bytes). Its length, or -1 when the
 * certificate has none or it does not fit. */
int rs_tls_peer_cn(rs_tls *t, char *out, size_t cap) {
    if (t->cn_elt.status != 1) return -1;
    size_t n = strlen(t->cn);
    if (n + 1 > cap) return -1;
    memcpy(out, t->cn, n + 1);
    return (int)n;
}

int rs_tls_last_error(rs_tls *t) { return br_ssl_engine_last_error(t->eng); }

unsigned rs_tls_version(rs_tls *t) { return br_ssl_engine_get_version(t->eng); }

/* Write all of buf and flush. 0 on success. */
int rs_tls_write(rs_tls *t, const unsigned char *buf, size_t len) {
    if (br_sslio_write_all(&t->ioc, buf, len) < 0) return -1;
    if (br_sslio_flush(&t->ioc) < 0) return -1;
    return 0;
}

/* Read at most cap bytes; the count, or -1 on error or close. */
int rs_tls_read(rs_tls *t, unsigned char *buf, size_t cap) {
    return br_sslio_read(&t->ioc, buf, cap);
}

void rs_tls_close(rs_tls *t) {
    if (t->fd >= 0) br_sslio_close(&t->ioc);
    t->fd = -1;
}

/* Free what rs_tls_new and the set functions allocated. The object must not be used afterwards. The Nim side
 * calls it from the destructor of the client, after closing a session that is still open. */
void rs_tls_free(rs_tls *t) {
    if (t == NULL) return;
    free((void *)t->ta.dn.data);
    if (t->ta.pkey.key_type == BR_KEYTYPE_EC) {
        free((void *)t->ta.pkey.key.ec.q);
    } else if (t->ta.pkey.key_type == BR_KEYTYPE_RSA) {
        free((void *)t->ta.pkey.key.rsa.n);
        free((void *)t->ta.pkey.key.rsa.e);
    }
    free(t->key.x);
    for (int i = 0; i < t->n_chain; i++) free(t->chain[i].data);
    free(t);
}
