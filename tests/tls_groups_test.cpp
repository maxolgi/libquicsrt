// tls_groups_test: the TLS stack quicsrt links (quicsrt::wt-deps) must put
// the ML-KEM hybrid first in a default client hello and carry a key share
// for it. lsquic builds the WT client's TLS context from library defaults,
// so this default is what makes the WebTransport tunnel - the stream's only
// confidentiality mechanism - post-quantum. A classical-only hello must fail
// here, not ship silently. Plain checks (not assert) so Release stays
// meaningful; one first flight over memory BIOs - no sockets, no threads.

#include <openssl/bio.h>
#include <openssl/ssl.h>

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <vector>

namespace
{

constexpr std::uint8_t  kRecordTypeHandshake    = 22;
constexpr std::uint8_t  kHandshakeClientHello   = 1;
constexpr std::uint16_t kExtSupportedGroups     = 10;
constexpr std::uint16_t kExtKeyShare            = 51;
constexpr std::uint16_t kGroupX25519Mlkem768    = 0x11ec;
constexpr std::size_t   kX25519Mlkem768ShareLen = 1216; // ML-KEM-768 encapsulation key + X25519 public value

int  g_checks = 0;
bool g_ok     = true;

bool Check(bool cond, const char* what)
{
    ++g_checks;
    if (!cond)
    {
        g_ok = false;
        std::fprintf(stderr, "tls_groups_test: FAIL: %s\n", what);
    }
    return cond;
}

// Bounds-checked big-endian cursor.
struct Cursor
{
    const std::uint8_t* p;
    std::size_t         n;
    std::size_t         off = 0;

    std::size_t Left() const { return off < n ? n - off : 0; }

    bool Skip(std::size_t len)
    {
        if (Left() < len)
        {
            return false;
        }
        off += len;
        return true;
    }

    bool U8(std::uint8_t& out)
    {
        if (!Skip(1))
        {
            return false;
        }
        out = p[off - 1];
        return true;
    }

    bool U16(std::uint16_t& out)
    {
        if (!Skip(2))
        {
            return false;
        }
        out = static_cast<std::uint16_t>((p[off - 2] << 8) | p[off - 1]);
        return true;
    }

    bool U24(std::size_t& out)
    {
        if (!Skip(3))
        {
            return false;
        }
        out = (static_cast<std::size_t>(p[off - 3]) << 16) | (static_cast<std::size_t>(p[off - 2]) << 8) | p[off - 1];
        return true;
    }
};

struct HelloGroups
{
    std::vector<std::uint16_t> supported;
    std::size_t                mlkem_share_len = 0; // 0: no X25519MLKEM768 key share
};

// Reads supported_groups and the X25519MLKEM768 entry of key_share from a
// ClientHello extension block (RFC 8446, Section 4.1.2 and 4.2.7/4.2.8).
bool ReadHelloGroups(Cursor exts, HelloGroups& out)
{
    std::uint16_t type = 0;
    std::uint16_t len  = 0;
    while (exts.U16(type) && exts.U16(len))
    {
        if (exts.Left() < len)
        {
            return false;
        }
        Cursor ext{exts.p, exts.off + len, exts.off};
        exts.Skip(len);
        std::uint16_t list_len = 0;
        if (type == kExtSupportedGroups && ext.U16(list_len))
        {
            std::uint16_t group = 0;
            while (ext.U16(group))
            {
                out.supported.push_back(group);
            }
        }
        else if (type == kExtKeyShare && ext.U16(list_len))
        {
            std::uint16_t group   = 0;
            std::uint16_t key_len = 0;
            while (ext.U16(group) && ext.U16(key_len) && ext.Skip(key_len))
            {
                if (group == kGroupX25519Mlkem768)
                {
                    out.mlkem_share_len = key_len;
                }
            }
        }
    }
    return !out.supported.empty();
}

// Strips the record and handshake headers off a first flight.
bool ReadClientHello(const std::vector<std::uint8_t>& flight, HelloGroups& out)
{
    Cursor        c{flight.data(), flight.size()};
    std::uint8_t  rec_type = 0;
    std::uint8_t  hs_type  = 0;
    std::uint16_t rec_len  = 0;
    std::size_t   hs_len   = 0;
    if (!c.U8(rec_type) || rec_type != kRecordTypeHandshake || !c.Skip(2) || !c.U16(rec_len) || c.Left() < rec_len)
    {
        return false;
    }
    c.n = c.off + rec_len;
    if (!c.U8(hs_type) || hs_type != kHandshakeClientHello || !c.U24(hs_len) || c.Left() < hs_len)
    {
        return false;
    }
    c.n                      = c.off + hs_len;
    std::uint8_t  sid_len    = 0;
    std::uint8_t  comp_len   = 0;
    std::uint16_t cipher_len = 0;
    std::uint16_t ext_len    = 0;
    if (!c.Skip(2 + 32) || !c.U8(sid_len) || !c.Skip(sid_len) || !c.U16(cipher_len) || !c.Skip(cipher_len) ||
        !c.U8(comp_len) || !c.Skip(comp_len) || !c.U16(ext_len) || c.Left() < ext_len)
    {
        return false;
    }
    return ReadHelloGroups({c.p, c.off + ext_len, c.off}, out);
}

// The context lsquic creates for the WT client (lsquic_enc_sess_ietf.c,
// create_new_ssl_ctx): library defaults, TLS 1.3 only.
SSL_CTX* NewWtTlsCtx()
{
    SSL_CTX* ctx = SSL_CTX_new(TLS_method());
    if (ctx == nullptr)
    {
        return nullptr;
    }
    if (SSL_CTX_set_min_proto_version(ctx, TLS1_3_VERSION) != 1 ||
        SSL_CTX_set_max_proto_version(ctx, TLS1_3_VERSION) != 1)
    {
        SSL_CTX_free(ctx);
        return nullptr;
    }
    return ctx;
}

// Everything a client from `ctx` writes before it has seen a peer.
std::vector<std::uint8_t> FirstFlight(SSL_CTX* ctx)
{
    std::vector<std::uint8_t> flight;
    SSL*                      ssl = SSL_new(ctx);
    if (ssl == nullptr)
    {
        return flight;
    }
    SSL_set_bio(ssl, BIO_new(BIO_s_mem()), BIO_new(BIO_s_mem()));
    SSL_set_connect_state(ssl);
    (void)SSL_do_handshake(ssl); // stops at WANT_READ on the empty read BIO
    char*      bytes = nullptr;
    const long len   = BIO_get_mem_data(SSL_get_wbio(ssl), &bytes);
    if (len > 0)
    {
        flight.assign(bytes, bytes + len);
    }
    SSL_free(ssl); // owns the BIOs
    return flight;
}

bool TestDefaultClientHelloOffersMlkem()
{
    SSL_CTX* ctx = NewWtTlsCtx();
    if (!Check(ctx != nullptr, "a TLS 1.3-only default context must be creatable"))
    {
        return false;
    }
    const std::vector<std::uint8_t> flight = FirstFlight(ctx);
    SSL_CTX_free(ctx);
    if (!Check(!flight.empty(), "the client must emit a first flight"))
    {
        return false;
    }
    HelloGroups groups;
    if (!Check(ReadClientHello(flight, groups), "the first flight must be a parseable ClientHello"))
    {
        return false;
    }
    Check(groups.supported.front() == kGroupX25519Mlkem768, "supported_groups must start with X25519MLKEM768");
    Check(groups.mlkem_share_len == kX25519Mlkem768ShareLen, "key_share must carry a full X25519MLKEM768 share");
    return g_ok;
}

} // namespace

int main()
{
    (void)TestDefaultClientHelloOffersMlkem();
    if (!g_ok)
    {
        std::fprintf(stderr, "tls_groups_test: FAILED\n");
        return 1;
    }
    std::printf("tls_groups_test: ALL CHECKS PASSED (%d)\n", g_checks);
    return 0;
}
