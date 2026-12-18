//! TLS over memory (no sockets), for platforms whose own TLS has no ALPN or no TLS 1.2: .NET Framework and Windows XP
//! to 8. It uses the BoringSSL already linked for QUIC.
//!
//! One `S5Tls` is one connection. Calls on the same connection must be serialized by the caller. The peer's certificate
//! is never accepted here: the handshake stops with `VERIFY` until the caller decides with `s5tls_verify_result`.

use boring_sys as ffi;
use std::ffi::{c_char, c_int, c_void};
use std::ptr;

const DONE: c_int = 1;
const WANT: c_int = 0;
const VERIFY: c_int = 2;
const FAIL: c_int = -1;

/// Signs `input` (not hashed) with `algorithm` (a TLS SignatureScheme). Returns the signature length, or 0.
pub type Sign = unsafe extern "C" fn(
    user: *mut c_void, algorithm: u16, input: *const u8, input_len: usize, out: *mut u8, max_out: usize,
) -> usize;

pub struct S5Tls {
    ctx: *mut ffi::SSL_CTX,
    ssl: *mut ffi::SSL,
    rbio: *mut ffi::BIO,
    wbio: *mut ffi::BIO,
    alpn: Vec<u8>,
    sign: Option<Sign>,
    user: *mut c_void,
    verified: c_int, // 0: not decided, 1: accepted, -1: rejected
    // Where the incoming bytes stand between TLS records, to tell a cut connection from a closed one.
    header: [u8; 5],
    header_len: usize,
    record_left: usize,
}

impl Drop for S5Tls {
    fn drop(&mut self) {
        unsafe {
            if !self.ssl.is_null() {
                ffi::SSL_free(self.ssl); // frees the BIOs too
            }
            if !self.ctx.is_null() {
                ffi::SSL_CTX_free(self.ctx);
            }
        }
    }
}

unsafe fn slice<'a>(p: *const u8, len: usize) -> &'a [u8] {
    if p.is_null() || len == 0 {
        &[]
    } else {
        std::slice::from_raw_parts(p, len)
    }
}

unsafe fn of<'a>(ssl: *const ffi::SSL) -> &'a mut S5Tls {
    &mut *(ffi::SSL_get_ex_data(ssl, 0) as *mut S5Tls)
}

unsafe extern "C" fn on_verify(ssl: *mut ffi::SSL, _alert: *mut u8) -> ffi::ssl_verify_result_t {
    match of(ssl).verified {
        1 => ffi::ssl_verify_result_t::ssl_verify_ok,
        -1 => ffi::ssl_verify_result_t::ssl_verify_invalid,
        _ => ffi::ssl_verify_result_t::ssl_verify_retry,
    }
}

/// The first of the server's protocols that the client offers; with none in common, no ALPN at all.
unsafe extern "C" fn on_alpn(
    ssl: *mut ffi::SSL, out: *mut *const u8, out_len: *mut u8, offered: *const u8, offered_len: u32, _: *mut c_void,
) -> c_int {
    let offered = slice(offered, offered_len as usize);
    let mut mine: &[u8] = &of(ssl).alpn;
    while let Some((&n, rest)) = mine.split_first() {
        let Some(name) = rest.get(..n as usize) else { break };
        let mut theirs = offered;
        while let Some((&m, tail)) = theirs.split_first() {
            let Some(candidate) = tail.get(..m as usize) else { break };
            if candidate == name {
                *out = name.as_ptr();
                *out_len = n;
                return ffi::SSL_TLSEXT_ERR_OK;
            }
            theirs = &tail[m as usize..];
        }
        mine = &rest[n as usize..];
    }
    ffi::SSL_TLSEXT_ERR_NOACK
}

unsafe extern "C" fn on_sign(
    ssl: *mut ffi::SSL, out: *mut u8, out_len: *mut usize, max_out: usize, algorithm: u16, input: *const u8,
    input_len: usize,
) -> ffi::ssl_private_key_result_t {
    let c = of(ssl);
    let n = match c.sign {
        Some(f) => f(c.user, algorithm, input, input_len, out, max_out),
        None => 0,
    };
    if n == 0 || n > max_out {
        return ffi::ssl_private_key_result_t::ssl_private_key_failure;
    }
    *out_len = n;
    ffi::ssl_private_key_result_t::ssl_private_key_success
}

unsafe extern "C" fn no_decrypt(
    _: *mut ffi::SSL, _: *mut u8, _: *mut usize, _: usize, _: *const u8, _: usize,
) -> ffi::ssl_private_key_result_t {
    ffi::ssl_private_key_result_t::ssl_private_key_failure
}

unsafe extern "C" fn no_complete(
    _: *mut ffi::SSL, _: *mut u8, _: *mut usize, _: usize,
) -> ffi::ssl_private_key_result_t {
    ffi::ssl_private_key_result_t::ssl_private_key_failure
}

static KEY_METHOD: ffi::SSL_PRIVATE_KEY_METHOD = ffi::SSL_PRIVATE_KEY_METHOD {
    sign: Some(on_sign),
    decrypt: Some(no_decrypt),
    complete: Some(no_complete),
};

/// Splits a list of 32-bit little-endian length + DER into its items; `None` if it is malformed.
fn ders(mut list: &[u8]) -> Option<Vec<&[u8]>> {
    let mut all = Vec::new();
    while !list.is_empty() {
        let n = u32::from_le_bytes(list.get(..4)?.try_into().ok()?) as usize;
        all.push(list.get(4..4usize.checked_add(n)?)?);
        list = &list[4 + n..];
    }
    Some(all)
}

/// A connection. `alpn` is in wire format (length-prefixed names) and may be empty. A client passes its SNI in
/// `server_name` (or null) and no certificate. A server passes its chain, leaf first, as length-prefixed DER, the
/// signature algorithms its key can do, and `sign`. Returns null if anything is not valid.
#[no_mangle]
pub unsafe extern "C" fn s5tls_new(
    server: c_int, min_version: u16, max_version: u16, alpn: *const u8, alpn_len: usize, server_name: *const c_char,
    chain: *const u8, chain_len: usize, algorithms: *const u16, algorithms_len: usize, sign: Option<Sign>,
    user: *mut c_void,
) -> *mut S5Tls {
    let server = server != 0;
    ffi::ERR_clear_error();
    let mut c = Box::new(S5Tls {
        ctx: ffi::SSL_CTX_new(ffi::TLS_method()),
        ssl: ptr::null_mut(),
        rbio: ptr::null_mut(),
        wbio: ptr::null_mut(),
        alpn: slice(alpn, alpn_len).to_vec(),
        sign,
        user,
        verified: 0,
        header: [0; 5],
        header_len: 0,
        record_left: 0,
    });
    if c.ctx.is_null()
        || ffi::SSL_CTX_set_min_proto_version(c.ctx, min_version) != 1
        || ffi::SSL_CTX_set_max_proto_version(c.ctx, max_version) != 1
    {
        return ptr::null_mut();
    }
    // Each connection has its own context, so nothing could ever resume a ticket.
    ffi::SSL_CTX_set_options(c.ctx, ffi::SSL_OP_NO_TICKET as u32);
    ffi::SSL_CTX_set_session_cache_mode(c.ctx, ffi::SSL_SESS_CACHE_OFF);

    if server {
        let Some(chain) = ders(slice(chain, chain_len)) else { return ptr::null_mut() };
        let buffers: Vec<_> =
            chain.iter().map(|d| ffi::CRYPTO_BUFFER_new(d.as_ptr(), d.len(), ptr::null_mut())).collect();
        let ok = !buffers.is_empty()
            && sign.is_some()
            && algorithms_len > 0
            && ffi::SSL_CTX_set_chain_and_key(c.ctx, buffers.as_ptr(), buffers.len(), ptr::null_mut(), &KEY_METHOD) == 1
            && ffi::SSL_CTX_set_signing_algorithm_prefs(c.ctx, algorithms, algorithms_len) == 1;
        for b in buffers {
            ffi::CRYPTO_BUFFER_free(b);
        }
        if !ok {
            return ptr::null_mut();
        }
        ffi::SSL_CTX_set_alpn_select_cb(c.ctx, Some(on_alpn), ptr::null_mut());
    } else {
        ffi::SSL_CTX_set_custom_verify(c.ctx, ffi::SSL_VERIFY_PEER, Some(on_verify));
    }

    c.ssl = ffi::SSL_new(c.ctx);
    if c.ssl.is_null() {
        return ptr::null_mut();
    }
    c.rbio = ffi::BIO_new(ffi::BIO_s_mem());
    c.wbio = ffi::BIO_new(ffi::BIO_s_mem());
    ffi::SSL_set_bio(c.ssl, c.rbio, c.wbio);
    if c.rbio.is_null() || c.wbio.is_null() {
        return ptr::null_mut();
    }
    if server {
        ffi::SSL_set_accept_state(c.ssl);
    } else {
        ffi::SSL_set_connect_state(c.ssl);
        if (!c.alpn.is_empty() && ffi::SSL_set_alpn_protos(c.ssl, c.alpn.as_ptr(), c.alpn.len() as _) != 0)
            || (!server_name.is_null() && ffi::SSL_set_tlsext_host_name(c.ssl, server_name) != 1)
        {
            return ptr::null_mut();
        }
    }
    let c = Box::into_raw(c);
    ffi::SSL_set_ex_data((*c).ssl, 0, c as *mut c_void);
    c
}

#[no_mangle]
pub unsafe extern "C" fn s5tls_free(c: *mut S5Tls) {
    if !c.is_null() {
        drop(Box::from_raw(c));
    }
}

/// 1: done; 0: needs more input; 2: the peer's certificate awaits `s5tls_verify_result`; -1: failed.
#[no_mangle]
pub unsafe extern "C" fn s5tls_handshake(c: *mut S5Tls) -> c_int {
    let c = &mut *c;
    ffi::ERR_clear_error();
    let r = ffi::SSL_do_handshake(c.ssl);
    if r == 1 {
        return DONE;
    }
    match ffi::SSL_get_error(c.ssl, r) {
        ffi::SSL_ERROR_WANT_READ => WANT,
        ffi::SSL_ERROR_WANT_CERTIFICATE_VERIFY => VERIFY,
        _ => FAIL,
    }
}

#[no_mangle]
pub unsafe extern "C" fn s5tls_verify_result(c: *mut S5Tls, accepted: c_int) {
    (*c).verified = if accepted == 1 { 1 } else { -1 };
}

/// Gives received bytes to the connection. Returns 1, or -1.
#[no_mangle]
pub unsafe extern "C" fn s5tls_in(c: *mut S5Tls, data: *const u8, len: usize) -> c_int {
    let c = &mut *c;
    let mut d = slice(data, len);
    if d.is_empty() {
        return 1;
    }
    if ffi::BIO_write(c.rbio, d.as_ptr() as *const _, d.len() as c_int) != d.len() as c_int {
        return FAIL;
    }
    while !d.is_empty() {
        if c.record_left > 0 {
            let n = c.record_left.min(d.len());
            c.record_left -= n;
            d = &d[n..];
            continue;
        }
        c.header[c.header_len] = d[0];
        c.header_len += 1;
        d = &d[1..];
        if c.header_len == 5 {
            c.header_len = 0;
            c.record_left = u16::from_be_bytes([c.header[3], c.header[4]]) as usize;
        }
    }
    1
}

/// 1 if what has been received ends exactly at the end of a record.
#[no_mangle]
pub unsafe extern "C" fn s5tls_at_boundary(c: *const S5Tls) -> c_int {
    ((*c).header_len == 0 && (*c).record_left == 0) as c_int
}

/// Takes bytes to send; 0 when there are none.
#[no_mangle]
pub unsafe extern "C" fn s5tls_out(c: *mut S5Tls, out: *mut u8, max: c_int) -> c_int {
    ffi::BIO_read((*c).wbio, out as *mut _, max).max(0)
}

/// Decrypted bytes. >0: how many; 0: the peer closed with close_notify; -1: needs more input; -2: failed.
/// With `max` 0 it only looks: 1 if there is something to read.
#[no_mangle]
pub unsafe extern "C" fn s5tls_read(c: *mut S5Tls, out: *mut u8, max: c_int) -> c_int {
    let c = &mut *c;
    ffi::ERR_clear_error();
    let mut one = 0u8;
    let r = if max > 0 {
        ffi::SSL_read(c.ssl, out as *mut _, max)
    } else {
        ffi::SSL_peek(c.ssl, &mut one as *mut u8 as *mut _, 1)
    };
    if r > 0 {
        return r;
    }
    match ffi::SSL_get_error(c.ssl, r) {
        ffi::SSL_ERROR_ZERO_RETURN => 0,
        ffi::SSL_ERROR_WANT_READ => -1,
        _ => -2,
    }
}

/// Encrypts all of `data`. Returns 1, or -1.
#[no_mangle]
pub unsafe extern "C" fn s5tls_write(c: *mut S5Tls, data: *const u8, len: c_int) -> c_int {
    ffi::ERR_clear_error();
    let mut done = 0;
    while done < len {
        let n = ffi::SSL_write((*c).ssl, data.add(done as usize) as *const _, len - done);
        if n <= 0 {
            return FAIL;
        }
        done += n;
    }
    1
}

/// Queues the close_notify. Reading still works afterwards.
#[no_mangle]
pub unsafe extern "C" fn s5tls_shutdown(c: *mut S5Tls) {
    ffi::ERR_clear_error();
    ffi::SSL_shutdown((*c).ssl);
}

/// The negotiated protocol. Returns its length; 0 if none.
#[no_mangle]
pub unsafe extern "C" fn s5tls_alpn(c: *const S5Tls, out: *mut u8, max: usize) -> usize {
    let (mut p, mut n) = (ptr::null(), 0);
    ffi::SSL_get0_alpn_selected((*c).ssl, &mut p, &mut n);
    let name = slice(p, n as usize);
    if name.is_empty() || name.len() > max {
        return 0;
    }
    ptr::copy_nonoverlapping(name.as_ptr(), out, name.len());
    name.len()
}

/// The negotiated version, as on the wire (0x0303, 0x0304).
#[no_mangle]
pub unsafe extern "C" fn s5tls_version(c: *const S5Tls) -> c_int {
    ffi::SSL_version((*c).ssl)
}

/// The negotiated cipher suite, as on the wire; 0 if none.
#[no_mangle]
pub unsafe extern "C" fn s5tls_cipher(c: *const S5Tls) -> c_int {
    let cipher = ffi::SSL_get_current_cipher((*c).ssl);
    if cipher.is_null() {
        0
    } else {
        ffi::SSL_CIPHER_get_protocol_id(cipher) as c_int
    }
}

/// The peer's certificate number `index`, leaf first, in DER. Returns its length (even if `max` is too small for it,
/// and then nothing is copied); 0 if there is none.
#[no_mangle]
pub unsafe extern "C" fn s5tls_peer_cert(c: *const S5Tls, index: usize, out: *mut u8, max: usize) -> usize {
    let all = ffi::SSL_get0_peer_certificates((*c).ssl) as *const ffi::OPENSSL_STACK;
    if all.is_null() || index >= ffi::OPENSSL_sk_num(all) as usize {
        return 0;
    }
    let one = ffi::OPENSSL_sk_value(all, index as _) as *const ffi::CRYPTO_BUFFER;
    let n = ffi::CRYPTO_BUFFER_len(one);
    if n <= max {
        ptr::copy_nonoverlapping(ffi::CRYPTO_BUFFER_data(one), out, n);
    }
    n
}

/// The last error of this thread, as text. Call it right after the call that failed. Returns its length.
#[no_mangle]
pub unsafe extern "C" fn s5tls_error(out: *mut u8, max: usize) -> usize {
    let e = ffi::ERR_get_error();
    if e == 0 || max == 0 {
        return 0;
    }
    ffi::ERR_error_string_n(e, out as *mut c_char, max as _);
    (0..max).position(|i| *out.add(i) == 0).unwrap_or(max)
}

/// Checks a TLS server's chain against `roots` (both as length-prefixed DER, leaf first), at the current time. For
/// Windows XP, whose CryptoAPI knows no ECDSA. It does not look at the name. Returns 0 if valid, an X509_V_ERR code, or
/// -1 if something cannot be read.
#[no_mangle]
pub unsafe extern "C" fn s5tls_verify_chain(
    chain: *const u8, chain_len: usize, roots: *const u8, roots_len: usize,
) -> c_int {
    ffi::ERR_clear_error();
    let (Some(chain), Some(roots)) = (ders(slice(chain, chain_len)), ders(slice(roots, roots_len))) else {
        return FAIL;
    };
    let parse = |d: &[u8]| {
        let mut p = d.as_ptr();
        ffi::d2i_X509(ptr::null_mut(), &mut p, d.len() as _)
    };
    let store = ffi::X509_STORE_new();
    let store_ctx = ffi::X509_STORE_CTX_new();
    let extra = ffi::OPENSSL_sk_new_null();
    let leaf = chain.first().map_or(ptr::null_mut(), |d| parse(d));
    let mut owned = vec![leaf];
    let mut result = FAIL;
    if !store.is_null() && !store_ctx.is_null() && !extra.is_null() && !leaf.is_null() {
        for d in &roots {
            let x = parse(d); // one odd root in the system's store must not disable the others
            if !x.is_null() {
                ffi::X509_STORE_add_cert(store, x);
                owned.push(x);
            }
        }
        for d in chain.iter().skip(1) {
            let x = parse(d);
            if !x.is_null() {
                ffi::OPENSSL_sk_push(extra, x as *mut _);
                owned.push(x);
            }
        }
        if ffi::X509_STORE_CTX_init(store_ctx, store, leaf, extra as *mut _) == 1
            && ffi::X509_STORE_CTX_set_default(store_ctx, c"ssl_server".as_ptr()) == 1
        {
            result = if ffi::X509_verify_cert(store_ctx) == 1 {
                0
            } else {
                match ffi::X509_STORE_CTX_get_error(store_ctx) as c_int {
                    0 => FAIL,
                    e => e,
                }
            };
        }
    }
    ffi::X509_STORE_CTX_free(store_ctx);
    ffi::X509_STORE_free(store);
    ffi::OPENSSL_sk_free(extra);
    for x in owned {
        if !x.is_null() {
            ffi::X509_free(x);
        }
    }
    result
}
