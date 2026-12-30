/* disco.h - being found on the network (0.22)
 *
 * A client that does not know the Amiga's address asks everybody: one UDP
 * packet to the broadcast address, with a number it made up. The agent
 * answers with its ports, version, name and its own address, and with an
 * HMAC-SHA-256 over all of that and the number, keyed with its token. Whoever
 * knows the token sees that this is its agent; the token itself never travels.
 *
 * The address is in there so that nobody can pass the question on, hand the
 * agent's answer back from his own address and be taken for the agent: a
 * client only takes an answer that comes from the address it names.
 *
 * Nothing in here touches the system: the same code is compiled on the
 * machine that builds the agent, to check it against the clients.
 *
 *   question, at least DISCO_ASK bytes, the rest zero:
 *       0  "AMIQ"
 *       4  format (2)
 *       5  three bytes, zero
 *       8  16 bytes made up by whoever asks
 *
 *   answer:
 *       0  "AMIA"
 *       4  format (2)
 *       5  flags: 1 = a token is set, 2 = the TLS port is open
 *       6  port, two bytes, high first
 *       8  TLS port, or 0
 *      10  length of the version
 *      11  length of the name
 *      12  the 16 bytes of the question
 *      28  the agent's own IPv4 address, four bytes as on the wire; zero if
 *          it could not tell, and then no client takes the answer
 *      32  32 bytes: HMAC-SHA-256, key = token, over "amiagent-discovery-2",
 *          bytes 0 to 31 of the answer, the version and the name
 *      64  the version, then the name
 *
 * A question shorter than DISCO_ASK is not answered, and DISCO_ASK is the
 * longest an answer gets: nobody gets more back than was sent, so the agent
 * is of no use for flooding a third party.
 */
#ifndef AMIAGENT_DISCO_H
#define AMIAGENT_DISCO_H

#include <string.h>

#define DISCO_PORT      7846
#define DISCO_ASK       128
#define DISCO_FORMAT    2
#define DISCO_NONCE     16
#define DISCO_HEAD      32
#define DISCO_MAC       32
#define DISCO_VERMAX    15
#define DISCO_NAMEMAX   48
#define DISCO_F_TOKEN   1
#define DISCO_F_TLS     2
#define DISCO_LABEL     "amiagent-discovery-2"

typedef unsigned int  disco_u32;        /* 32 bits here and on the build machine */
typedef unsigned char disco_u8;

struct disco_sha {
    disco_u32 h[8];
    disco_u8 block[64];
    unsigned int used;
    disco_u32 total;                    /* bytes; nothing here comes near 4 GB */
};

static const disco_u32 disco_k[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
};

#define DISCO_ROR(x, n) (((x) >> (n)) | ((x) << (32 - (n))))

static void disco_sha_block(struct disco_sha *s, const disco_u8 *p)
{
    disco_u32 w[64], a, b, c, d, e, f, g, h, t1, t2;
    int i;

    for (i = 0; i < 16; i++, p += 4)
        w[i] = ((disco_u32)p[0] << 24) | ((disco_u32)p[1] << 16) | ((disco_u32)p[2] << 8) | p[3];
    for (; i < 64; i++) {
        disco_u32 s0 = DISCO_ROR(w[i - 15], 7) ^ DISCO_ROR(w[i - 15], 18) ^ (w[i - 15] >> 3);
        disco_u32 s1 = DISCO_ROR(w[i - 2], 17) ^ DISCO_ROR(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    a = s->h[0]; b = s->h[1]; c = s->h[2]; d = s->h[3];
    e = s->h[4]; f = s->h[5]; g = s->h[6]; h = s->h[7];
    for (i = 0; i < 64; i++) {
        t1 = h + (DISCO_ROR(e, 6) ^ DISCO_ROR(e, 11) ^ DISCO_ROR(e, 25)) + ((e & f) ^ (~e & g))
             + disco_k[i] + w[i];
        t2 = (DISCO_ROR(a, 2) ^ DISCO_ROR(a, 13) ^ DISCO_ROR(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
        h = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    s->h[0] += a; s->h[1] += b; s->h[2] += c; s->h[3] += d;
    s->h[4] += e; s->h[5] += f; s->h[6] += g; s->h[7] += h;
}

static void disco_sha_init(struct disco_sha *s)
{
    s->h[0] = 0x6a09e667; s->h[1] = 0xbb67ae85; s->h[2] = 0x3c6ef372; s->h[3] = 0xa54ff53a;
    s->h[4] = 0x510e527f; s->h[5] = 0x9b05688c; s->h[6] = 0x1f83d9ab; s->h[7] = 0x5be0cd19;
    s->used = 0;
    s->total = 0;
}

static void disco_sha_add(struct disco_sha *s, const void *data, unsigned int len)
{
    const disco_u8 *p = (const disco_u8 *)data;
    s->total += len;
    while (len--) {
        s->block[s->used++] = *p++;
        if (s->used == 64) { disco_sha_block(s, s->block); s->used = 0; }
    }
}

static void disco_sha_end(struct disco_sha *s, disco_u8 out[32])
{
    disco_u32 bits = s->total << 3, high = s->total >> 29;
    disco_u8 tail[8];
    static const disco_u8 one = 0x80, zero = 0;
    int i;

    disco_sha_add(s, &one, 1);
    while (s->used != 56) disco_sha_add(s, &zero, 1);
    tail[0] = (disco_u8)(high >> 24); tail[1] = (disco_u8)(high >> 16);
    tail[2] = (disco_u8)(high >> 8);  tail[3] = (disco_u8)high;
    tail[4] = (disco_u8)(bits >> 24); tail[5] = (disco_u8)(bits >> 16);
    tail[6] = (disco_u8)(bits >> 8);  tail[7] = (disco_u8)bits;
    disco_sha_add(s, tail, 8);
    for (i = 0; i < 8; i++) {
        out[i * 4]     = (disco_u8)(s->h[i] >> 24);
        out[i * 4 + 1] = (disco_u8)(s->h[i] >> 16);
        out[i * 4 + 2] = (disco_u8)(s->h[i] >> 8);
        out[i * 4 + 3] = (disco_u8)s->h[i];
    }
}

/* HMAC-SHA-256 over up to three pieces. */
static void disco_hmac(const void *key, unsigned int keylen,
                       const void *a, unsigned int alen,
                       const void *b, unsigned int blen,
                       const void *c, unsigned int clen, disco_u8 out[32])
{
    struct disco_sha s;
    disco_u8 k[64], pad[64], inner[32];
    int i;

    memset(k, 0, sizeof k);
    if (keylen > 64) {
        disco_sha_init(&s);
        disco_sha_add(&s, key, keylen);
        disco_sha_end(&s, k);
    } else if (keylen) {
        memcpy(k, key, keylen);
    }
    for (i = 0; i < 64; i++) pad[i] = k[i] ^ 0x36;
    disco_sha_init(&s);
    disco_sha_add(&s, pad, 64);
    disco_sha_add(&s, a, alen);
    disco_sha_add(&s, b, blen);
    disco_sha_add(&s, c, clen);
    disco_sha_end(&s, inner);
    for (i = 0; i < 64; i++) pad[i] = k[i] ^ 0x5c;
    disco_sha_init(&s);
    disco_sha_add(&s, pad, 64);
    disco_sha_add(&s, inner, 32);
    disco_sha_end(&s, out);
    memset(k, 0, sizeof k);
    memset(pad, 0, sizeof pad);
}

/* The answer to `ask`, written to `out`, which holds DISCO_ASK bytes. Returns
 * its length, or 0 for something that is not a question to be answered.
 * `token` may be empty; `tlsport` is 0 without TLS; `address` is the four
 * bytes of the agent's own address. */
static unsigned int disco_answer(const disco_u8 *ask, unsigned int asklen, disco_u8 *out,
                                 const char *token, unsigned int port, unsigned int tlsport,
                                 const disco_u8 *address,
                                 const char *version, const char *name)
{
    unsigned int vlen = (unsigned int)strlen(version), nlen = (unsigned int)strlen(name);
    unsigned int tlen = (unsigned int)strlen(token);
    disco_u8 text[DISCO_VERMAX + DISCO_NAMEMAX];

    if (asklen < DISCO_ASK || memcmp(ask, "AMIQ", 4) != 0 || ask[4] != DISCO_FORMAT) return 0;
    if (vlen > DISCO_VERMAX) vlen = DISCO_VERMAX;
    if (nlen > DISCO_NAMEMAX) nlen = DISCO_NAMEMAX;

    memcpy(out, "AMIA", 4);
    out[4] = DISCO_FORMAT;
    out[5] = (disco_u8)((tlen ? DISCO_F_TOKEN : 0) | (tlsport ? DISCO_F_TLS : 0));
    out[6] = (disco_u8)(port >> 8);    out[7] = (disco_u8)port;
    out[8] = (disco_u8)(tlsport >> 8); out[9] = (disco_u8)tlsport;
    out[10] = (disco_u8)vlen;
    out[11] = (disco_u8)nlen;
    memcpy(out + 12, ask + 8, DISCO_NONCE);
    memcpy(out + 12 + DISCO_NONCE, address, 4);
    memcpy(text, version, vlen);
    memcpy(text + vlen, name, nlen);
    disco_hmac(token, tlen, DISCO_LABEL, (unsigned int)sizeof DISCO_LABEL - 1,
               out, DISCO_HEAD, text, vlen + nlen, out + DISCO_HEAD);
    memcpy(out + DISCO_HEAD + DISCO_MAC, text, vlen + nlen);
    return DISCO_HEAD + DISCO_MAC + vlen + nlen;
}

#endif
