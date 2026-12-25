/*
 * kdc_tls.c — tiny macOS socket + SecureTransport bridge for btether.
 * KDE Connect v8 swaps TLS roles: the TCP initiator is the TLS server, the
 * acceptor is the TLS client. Both sides pin self-signed certificates by hand.
 */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <pthread.h>
#include <malloc/malloc.h>
#include <sys/wait.h>
#include <unistd.h>

#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Security/SecureTransport.h>
#import <Cocoa/Cocoa.h>
#import <UserNotifications/UserNotifications.h>
#include <Security/Security.h>
#include <CoreAudio/CoreAudio.h>
#include <AudioToolbox/AudioToolbox.h>
#include <ApplicationServices/ApplicationServices.h>
#include <Carbon/Carbon.h>
#include <dlfcn.h>

#define BT_MAX_CONN 8
#define BT_MAX_LINE 65536

typedef struct {
    int used;
    int fd;
    SSLContextRef ctx;
    char peer_ip[64];
    int peer_port;
    char plain[BT_MAX_LINE];
    int plain_len;
    char fp[128];
} BtConn;

static SecIdentityRef g_identity = NULL;
static BtConn g_conns[BT_MAX_CONN];

static OSStatus bt_read_cb(SSLConnectionRef ref, void *data, size_t *len) {
    int fd = (int)(intptr_t)ref;
    size_t want = *len, got = 0;
    uint8_t *p = (uint8_t *)data;
    while (got < want) {
        ssize_t n = read(fd, p + got, want - got);
        if (n > 0) {
            got += (size_t)n;
        } else if (n == 0) {
            *len = got;
            return got == want ? noErr : errSSLClosedGraceful;
        } else {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                *len = got;
                return errSSLWouldBlock;
            }
            if (errno == ECONNRESET || errno == EPIPE || errno == ENOTCONN) {
                *len = got;
                return got > 0 ? errSSLWouldBlock : errSSLClosedGraceful;
            }
            *len = got;
            return errSSLClosedAbort;
        }
    }
    *len = got;
    return noErr;
}

static OSStatus bt_write_cb(SSLConnectionRef ref, const void *data, size_t *len) {
    int fd = (int)(intptr_t)ref;
    size_t want = *len, sent = 0;
    const uint8_t *p = (const uint8_t *)data;
    while (sent < want) {
        ssize_t n = write(fd, p + sent, want - sent);
        if (n > 0) {
            sent += (size_t)n;
        } else if (n == 0) {
            *len = sent;
            return sent == want ? noErr : errSSLClosedGraceful;
        } else {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                *len = sent;
                return errSSLWouldBlock;
            }
            if (errno == EPIPE || errno == ECONNRESET || errno == ESHUTDOWN) {
                *len = sent;
                return errSSLClosedGraceful;
            }
            *len = sent;
            return errSSLClosedAbort;
        }
    }
    *len = sent;
    return noErr;
}

static int bt_wait_io(int fd, short events, int ms) {
    struct pollfd pfd;
    pfd.fd = fd;
    pfd.events = events;
    pfd.revents = 0;
    return poll(&pfd, 1, ms);
}

static OSStatus bt_drive_handshake(SSLContextRef ctx, int fd, int timeout_ms) {
    OSStatus st = errSSLWouldBlock;
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    while (st == errSSLWouldBlock || st == errSSLPeerAuthCompleted || st == errSSLClientCertRequested) {
        if ((CFAbsoluteTimeGetCurrent() - start) * 1000.0 > (double)timeout_ms) return errSSLWouldBlock;
        st = SSLHandshake(ctx);
        if (st == errSSLWouldBlock) bt_wait_io(fd, POLLIN, 50);
    }
    return st;
}

static SSLContextRef bt_new_tls(int fd, int is_server) {
    SSLContextRef ctx = SSLCreateContext(kCFAllocatorDefault,
        is_server ? kSSLServerSide : kSSLClientSide, kSSLStreamType);
    if (!ctx) return NULL;
    SSLSetIOFuncs(ctx, bt_read_cb, bt_write_cb);
    SSLSetConnection(ctx, (SSLConnectionRef)(intptr_t)fd);
    if (g_identity) {
        const void *vals[1] = { g_identity };
        CFArrayRef certs = CFArrayCreate(kCFAllocatorDefault, vals, 1, &kCFTypeArrayCallBacks);
        if (certs) {
            SSLSetCertificate(ctx, certs);
            CFRelease(certs);
        }
    }
    if (is_server) {
        SSLSetClientSideAuthenticate(ctx, kAlwaysAuthenticate);
        SSLSetSessionOption(ctx, kSSLSessionOptionBreakOnClientAuth, true);
    } else {
        SSLSetSessionOption(ctx, kSSLSessionOptionBreakOnServerAuth, true);
        SSLSetSessionOption(ctx, kSSLSessionOptionBreakOnCertRequested, true);
    }
    return ctx;
}

static void bt_peer_fp(SSLContextRef ctx, char *out, int cap) {
    out[0] = 0;
    SecTrustRef trust = NULL;
    if (SSLCopyPeerTrust(ctx, &trust) != noErr || !trust) return;
    CFArrayRef chain = SecTrustCopyCertificateChain(trust);
    if (!chain) {
        CFRelease(trust);
        return;
    }
    if (CFArrayGetCount(chain) > 0) {
        SecCertificateRef leaf = (SecCertificateRef)CFArrayGetValueAtIndex(chain, 0);
        if (leaf) {
            CFDataRef der = SecCertificateCopyData(leaf);
            if (der) {
                unsigned char md[CC_SHA256_DIGEST_LENGTH];
                CC_SHA256(CFDataGetBytePtr(der), (CC_LONG)CFDataGetLength(der), md);
                int pos = 0;
                for (int i = 0; i < CC_SHA256_DIGEST_LENGTH && pos + 4 < cap; i++) {
                    pos += snprintf(out + pos, (size_t)(cap - pos), i ? ":%02x" : "%02x", md[i]);
                }
                CFRelease(der);
            }
        }
    }
    CFRelease(chain);
    CFRelease(trust);
}

static void bt_conn_clear(int id) {
    BtConn *c = &g_conns[id];
    if (c->ctx) {
        SSLClose(c->ctx);
        CFRelease(c->ctx);
    }
    if (c->fd >= 0) {
        shutdown(c->fd, SHUT_RDWR);
        close(c->fd);
    }
    memset(c, 0, sizeof(*c));
    c->fd = -1;
}

static int bt_slot(void) {
    for (int i = 0; i < BT_MAX_CONN; i++) {
        if (!g_conns[i].used) return i;
    }
    return -1;
}

// Returns the CN of the first PEM certificate in a file as UTF-8 (device id extraction).
// Blood [u8] slices arrive as (ptr, len) pairs, hence the 4-argument signature.
int bt_cert_cn(const char *path, size_t path_len, char *out, size_t cap) {
    if (!path || !out || cap < 2) return 0;
    out[0] = 0;
    NSString *pathStr = [[NSString alloc] initWithBytes:path length:path_len encoding:NSUTF8StringEncoding];
    NSString *pem = [NSString stringWithContentsOfFile:pathStr encoding:NSUTF8StringEncoding error:nil];
    if (!pem) return 0;
    NSMutableString *b64 = [NSMutableString string];
    for (NSString *rawLine in [pem componentsSeparatedByString:@"\n"]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (line.length == 0 || [line hasPrefix:@"-----"]) continue;
        [b64 appendString:line];
    }
    NSData *der = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    if (!der) return 0;
    SecCertificateRef cert = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)der);
    if (!cert) return 0;
    CFStringRef cn = NULL;
    OSStatus cnStatus = SecCertificateCopyCommonName(cert, &cn);
    CFRelease(cert);
    if (cnStatus != errSecSuccess || !cn) return 0;
    NSString *s = (__bridge NSString *)cn;
    const char *u = s.UTF8String;
    size_t n = u ? strlen(u) : 0;
    if (n >= cap) n = cap - 1;
    if (u && n) memcpy(out, u, n);
    out[n] = 0;
    CFRelease(cn);
    return (int)n;
}

static BOOL bt_run_openssl(NSArray<NSString *> *args) {
    NSTask *t = [[NSTask alloc] init];
    t.executableURL = [NSURL fileURLWithPath:@"/usr/bin/openssl"];
    t.arguments = args;
    t.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    t.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError *err = nil;
    if (![t launchAndReturnError:&err]) return NO;
    [t waitUntilExit];
    return t.terminationStatus == 0;
}

static NSString *bt_random_hex(int nbytes) {
    NSMutableString *s = [NSMutableString stringWithCapacity:(NSUInteger)nbytes * 2];
    for (int i = 0; i < nbytes; i++) {
        uint8_t b = 0;
        SecRandomCopyBytes(kSecRandomDefault, 1, &b);
        [s appendFormat:@"%02x", b];
    }
    return s;
}

// Generates a fresh btether TLS identity (EC P-256 key + self-signed cert with CN=deviceId,
// exported as PKCS#12) into `dir` for standalone installs without Tether. Returns 0 on success.
int bt_generate_identity(const char *dir, size_t dlen) {
    if (!dir || dlen == 0 || dlen >= 1024) return -1;
    char dbuf[1024];
    memcpy(dbuf, dir, dlen);
    dbuf[dlen] = 0;
    NSString *dirStr = [NSString stringWithUTF8String:dbuf];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *err = nil;
    if (![fm createDirectoryAtPath:dirStr withIntermediateDirectories:YES attributes:nil error:&err]) return -2;
    NSString *deviceId = bt_random_hex(16);
    NSString *pass = bt_random_hex(24);
    NSString *keyPath = [dirStr stringByAppendingPathComponent:@"key.pem"];
    NSString *certPath = [dirStr stringByAppendingPathComponent:@"certificate.pem"];
    NSString *p12Path = [dirStr stringByAppendingPathComponent:@"identity.p12"];
    NSString *passPath = [dirStr stringByAppendingPathComponent:@"identity.pass"];
    if (!bt_run_openssl(@[@"ecparam", @"-name", @"prime256v1", @"-genkey", @"-noout", @"-out", keyPath])) return -3;
    if (!bt_run_openssl(@[@"req", @"-new", @"-x509", @"-key", keyPath, @"-out", certPath,
                         @"-days", @"3650", @"-subj", [NSString stringWithFormat:@"/CN=%@", deviceId]])) return -4;
    NSArray *pkcsArgs = @[@"pkcs12", @"-export", @"-legacy", @"-out", p12Path, @"-inkey", keyPath, @"-in", certPath,
                          @"-passout", [NSString stringWithFormat:@"pass:%@", pass]];
    if (!bt_run_openssl(pkcsArgs)) {
        pkcsArgs = @[@"pkcs12", @"-export", @"-out", p12Path, @"-inkey", keyPath, @"-in", certPath,
                     @"-passout", [NSString stringWithFormat:@"pass:%@", pass]];
        if (!bt_run_openssl(pkcsArgs)) return -5;
    }
    if (![pass writeToFile:passPath atomically:YES encoding:NSUTF8StringEncoding error:&err]) return -6;
    [fm removeItemAtPath:keyPath error:nil];
    for (NSString *p in @[p12Path, passPath]) {
        [fm setAttributes:@{NSFilePosixPermissions: @0600} ofItemAtPath:p error:nil];
    }
    return 0;
}

int bt_init(const char *p12_path, const char *passphrase) {
    FILE *f = fopen(p12_path, "rb");
    if (!f) return -1;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz <= 0 || sz > 1024 * 1024) {
        fclose(f);
        return -2;
    }
    uint8_t *buf = (uint8_t *)malloc((size_t)sz);
    if (!buf) {
        fclose(f);
        return -3;
    }
    if (fread(buf, 1, (size_t)sz, f) != (size_t)sz) {
        free(buf);
        fclose(f);
        return -4;
    }
    fclose(f);
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, buf, (CFIndex)sz);
    free(buf);
    if (!data) return -5;
    CFStringRef pw = CFStringCreateWithCString(kCFAllocatorDefault, passphrase, kCFStringEncodingUTF8);
    const void *keys[2] = { kSecImportExportPassphrase, kSecImportToMemoryOnly };
    const void *vals[2] = { pw, kCFBooleanTrue };
    CFDictionaryRef opts = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFArrayRef items = NULL;
    OSStatus st = SecPKCS12Import(data, opts, &items);
    CFRelease(opts);
    CFRelease(pw);
    CFRelease(data);
    if (st != errSecSuccess || !items || CFArrayGetCount(items) == 0) {
        if (items) CFRelease(items);
        return -6;
    }
    CFDictionaryRef first = (CFDictionaryRef)CFArrayGetValueAtIndex(items, 0);
    CFTypeRef id = CFDictionaryGetValue(first, kSecImportItemIdentity);
    if (!id) {
        CFRelease(items);
        return -7;
    }
    if (g_identity) CFRelease(g_identity);
    g_identity = (SecIdentityRef)CFRetain(id);
    CFRelease(items);
    return 0;
}

static int bt_set_common_opts(int fd) {
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    // Detect a peer that vanished (Wi-Fi off / network change) within ~a minute instead of
    // holding a stale "connected" socket: idle 30s, probe every 10s, 3 strikes. The daemon
    // then drops active and the dial fallback (LAN -> peer_alt) engages on its own.
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
    int idleSec = 30;
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idleSec, sizeof(idleSec));
    int intSec = 10;
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intSec, sizeof(intSec));
    int cnt = 3;
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof(cnt));
    return 0;
}

int bt_listener_open(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 16) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

int bt_udp_open(int port) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    return fd;
}

int bt_udp_send(int fd, const char *ip, size_t ip_len, int port, const char *data, size_t len) {
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    char ipbuf[64];
    if (ip_len >= sizeof(ipbuf)) return -1;
    memcpy(ipbuf, ip, ip_len);
    ipbuf[ip_len] = 0;
    if (ip_len == 0) {
        addr.sin_addr.s_addr = htonl(INADDR_BROADCAST);
    } else if (inet_pton(AF_INET, ipbuf, &addr.sin_addr) != 1) {
        return -1;
    }
    ssize_t n = sendto(fd, data, len, 0, (struct sockaddr *)&addr, sizeof(addr));
    return n == (ssize_t)len ? 0 : -1;
}

int bt_udp_recv(int fd, char *buf, size_t cap, char *from_ip, size_t ip_cap) {
    struct sockaddr_in addr;
    socklen_t alen = sizeof(addr);
    ssize_t n = recvfrom(fd, buf, cap, 0, (struct sockaddr *)&addr, &alen);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK) return 0;
        return -1;
    }
    if (from_ip && ip_cap > 0) inet_ntop(AF_INET, &addr.sin_addr, from_ip, (socklen_t)ip_cap);
    return (int)n;
}

int bt_accept(int listener_fd) {
    int id = bt_slot();
    if (id < 0) return -2;
    struct sockaddr_in peer;
    socklen_t plen = sizeof(peer);
    int fd = accept(listener_fd, (struct sockaddr *)&peer, &plen);
    if (fd < 0) return -1;
    bt_set_common_opts(fd);

    char line[BT_MAX_LINE];
    int n = 0;
    struct timeval tv;
    tv.tv_sec = 5;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    CFAbsoluteTime accept_start = CFAbsoluteTimeGetCurrent();
    while (n < BT_MAX_LINE - 1) {
        if (CFAbsoluteTimeGetCurrent() - accept_start > 8.0) { close(fd); return -3; }
        char c;
        ssize_t r = read(fd, &c, 1);
        if (r == 1) {
            if (c == '\n') break;
            line[n++] = c;
        } else if (r < 0 && errno == EINTR) {
            continue;
        } else {
            close(fd);
            return -3;
        }
    }
    line[n] = 0;

    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    SSLContextRef ctx = bt_new_tls(fd, 0);
    if (!ctx) {
        close(fd);
        return -4;
    }
    OSStatus st = bt_drive_handshake(ctx, fd, 10000);
    if (st != noErr) {
        fprintf(stderr, "[kdc_tls] accept handshake failed status=%d\n", (int)st);
        SSLClose(ctx);
        CFRelease(ctx);
        close(fd);
        return -5;
    }

    BtConn *c = &g_conns[id];
    memset(c, 0, sizeof(*c));
    c->used = 1;
    c->fd = fd;
    c->ctx = ctx;
    inet_ntop(AF_INET, &peer.sin_addr, c->peer_ip, sizeof(c->peer_ip));
    c->peer_port = ntohs(peer.sin_port);
    c->plain_len = n;
    if (n < BT_MAX_LINE) memcpy(c->plain, line, (size_t)n + 1);
    bt_peer_fp(ctx, c->fp, sizeof(c->fp));
    return id;
}

static int bt_resolve_ipv4(const char *host, struct sockaddr_in *out) {
    if (inet_pton(AF_INET, host, &out->sin_addr) == 1) return 0;
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *res = NULL;
    if (getaddrinfo(host, NULL, &hints, &res) != 0 || !res) return -1;
    uint16_t port = out->sin_port;  // resolved addr has port 0 (NULL service): preserve caller's
    *out = *(struct sockaddr_in *)res->ai_addr;
    out->sin_port = port;
    freeaddrinfo(res);
    return 0;
}

int bt_connect(const char *ip, size_t ip_len, int port, const char *identity_line, size_t len) {
    int id = bt_slot();
    if (id < 0) return -2;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    bt_set_common_opts(fd);
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    char ipbuf[64];
    if (ip_len >= sizeof(ipbuf)) { close(fd); return -1; }
    memcpy(ipbuf, ip, ip_len);
    ipbuf[ip_len] = 0;
    if (bt_resolve_ipv4(ipbuf, &addr) != 0) {
        close(fd);
        return -1;
    }
    int flags0 = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags0 | O_NONBLOCK);
    int cr = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (cr != 0 && errno != EINPROGRESS) {
        close(fd);
        return -3;
    }
    if (cr != 0) {
        if (bt_wait_io(fd, POLLOUT, 6000) <= 0) { close(fd); return -3; }
        int soerr = 0; socklen_t sl = sizeof(soerr);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &sl) != 0 || soerr != 0) { close(fd); return -3; }
    }
    fcntl(fd, F_SETFL, flags0 & ~O_NONBLOCK);
    if (write(fd, identity_line, len) != (ssize_t)len) {
        close(fd);
        return -4;
    }
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    SSLContextRef ctx = bt_new_tls(fd, 1);
    if (!ctx) {
        close(fd);
        return -5;
    }
    OSStatus st = bt_drive_handshake(ctx, fd, 10000);
    if (st != noErr) {
        SSLClose(ctx);
        CFRelease(ctx);
        close(fd);
        return -6;
    }
    BtConn *c = &g_conns[id];
    memset(c, 0, sizeof(*c));
    c->used = 1;
    c->fd = fd;
    c->ctx = ctx;
    snprintf(c->peer_ip, sizeof(c->peer_ip), "%s", ipbuf);
    c->peer_port = port;
    bt_peer_fp(ctx, c->fp, sizeof(c->fp));
    return id;
}

int bt_conn_fd(int id) {
    if (id < 0 || id >= BT_MAX_CONN || !g_conns[id].used) return -1;
    return g_conns[id].fd;
}

int bt_conn_recv(int id, char *buf, size_t cap) {
    if (id < 0 || id >= BT_MAX_CONN || !g_conns[id].used) return -1;
    BtConn *c = &g_conns[id];
    size_t got = 0;
    OSStatus st = SSLRead(c->ctx, buf, cap, &got);
    if (got > 0) return (int)got;
    if (st == errSSLWouldBlock) return 0;
    return -1;
}

int bt_conn_send(int id, const char *buf, size_t len) {
    if (id < 0 || id >= BT_MAX_CONN || !g_conns[id].used) return -1;
    BtConn *c = &g_conns[id];
    size_t off = 0;
    while (off < len) {
        size_t w = 0;
        OSStatus st = SSLWrite(c->ctx, buf + off, len - off, &w);
        off += w;
        if (st == errSSLWouldBlock) {
            bt_wait_io(c->fd, POLLOUT, 200);
            continue;
        }
        if (st != noErr) return -1;
    }
    /* flush SecureTransport's pending record tail */
    for (int i = 0; i < 50; i++) {
        size_t w = 0;
        OSStatus st = SSLWrite(c->ctx, NULL, 0, &w);
        if (st == errSSLWouldBlock) {
            bt_wait_io(c->fd, POLLOUT, 50);
            continue;
        }
        if (st != noErr) return -1;
        break;
    }
    return len;
}

void bt_conn_close(int id) {
    if (id < 0 || id >= BT_MAX_CONN || !g_conns[id].used) return;
    bt_conn_clear(id);
}

int bt_conn_fingerprint(int id, char *out, size_t cap) {
    if (id < 0 || id >= BT_MAX_CONN || !g_conns[id].used || !out || cap == 0) return -1;
    int n = snprintf(out, cap, "%s", g_conns[id].fp);
    return n > 0 ? n : 0;
}

int bt_conn_plain(int id, char *out, size_t cap) {
    if (id < 0 || id >= BT_MAX_CONN || !g_conns[id].used || !out || cap == 0) return -1;
    int n = snprintf(out, cap, "%s", g_conns[id].plain);
    if (n < 0) return 0;
    if ((size_t)n >= cap) return (int)(cap - 1);
    return n;
}

int bt_conn_peer_ip(int id, char *out, size_t cap) {
    if (id < 0 || id >= BT_MAX_CONN || !g_conns[id].used || !out || cap == 0) return -1;
    int n = snprintf(out, cap, "%s", g_conns[id].peer_ip);
    return n > 0 ? n : 0;
}

/* bit 0 = listener, bit 1 = udp, bit 2 = control listener, bits 3.. = connection slot readable */
int bt_poll(int listener_fd, int udp_fd, int ctl_fd, int timeout_ms) {
    struct pollfd pfds[3 + BT_MAX_CONN];
    int nfds = 0;
    int li = -1, ui = -1, ci = -1;
    if (listener_fd >= 0) { li = nfds; pfds[nfds].fd = listener_fd; pfds[nfds].events = POLLIN; pfds[nfds].revents = 0; nfds++; }
    if (udp_fd >= 0) { ui = nfds; pfds[nfds].fd = udp_fd; pfds[nfds].events = POLLIN; pfds[nfds].revents = 0; nfds++; }
    if (ctl_fd >= 0) { ci = nfds; pfds[nfds].fd = ctl_fd; pfds[nfds].events = POLLIN; pfds[nfds].revents = 0; nfds++; }
    int cidx[BT_MAX_CONN];
    for (int i = 0; i < BT_MAX_CONN; i++) {
        cidx[i] = -1;
        if (g_conns[i].used) {
            cidx[i] = nfds;
            pfds[nfds].fd = g_conns[i].fd;
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            nfds++;
        }
    }
    int pr = poll(pfds, (nfds_t)nfds, timeout_ms);
    if (pr <= 0) return 0;
    int bits = 0;
    if (li >= 0 && (pfds[li].revents & (POLLIN | POLLERR | POLLHUP))) bits |= 1;
    if (ui >= 0 && (pfds[ui].revents & POLLIN)) bits |= 2;
    if (ci >= 0 && (pfds[ci].revents & POLLIN)) bits |= 4;
    for (int i = 0; i < BT_MAX_CONN; i++) {
        if (cidx[i] >= 0 && (pfds[cidx[i]].revents & (POLLIN | POLLERR | POLLHUP | POLLNVAL))) bits |= (1 << (3 + i));
    }
    return bits;
}

/* Localhost control plane: one-line commands to the running daemon. */
int bt_ctl_listen(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(17416);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) { close(fd); return -1; }
    if (listen(fd, 8) != 0) { close(fd); return -1; }
    return fd;
}

int bt_ctl_accept(int ctl_fd) {
    int fd = accept(ctl_fd, NULL, NULL);
    if (fd >= 0) {
        struct timeval tv;
        tv.tv_sec = 1;
        tv.tv_usec = 0;
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        tv.tv_sec = 5;
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    }
    return fd;
}

int bt_ctl_client(const char *req, size_t len, char *resp, size_t cap) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval tv;
    tv.tv_sec = 90; tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(17416);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) { close(fd); return -1; }
    char *out = (char *)malloc(len + 1);
    if (!out) { close(fd); return -1; }
    memcpy(out, req, len);
    out[len] = '\n';
    size_t off = 0, total = len + 1;
    while (off < total) {
        ssize_t w = send(fd, out + off, total - off, 0);
        if (w <= 0) { free(out); close(fd); return -1; }
        off += (size_t)w;
    }
    free(out);
    size_t got = 0;
    while (got + 1 < cap) {
        ssize_t n = read(fd, resp + got, cap - 1 - got);
        if (n <= 0) break;
        got += (size_t)n;
    }
    resp[got] = 0;
    close(fd);
    return (int)got;
}

int bt_set_clipboard(const char *data, size_t len) {
    FILE *p = popen("/usr/bin/pbcopy", "w");
    if (!p) return -1;
    size_t w = fwrite(data, 1, len, p);
    int rc = pclose(p);
    return (w == len && rc == 0) ? 0 : -1;
}

int bt_ctl_read(int fd, char *buf, size_t cap) {
    if (fd < 0 || cap < 2) return -1;
    size_t got = 0;
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    while (got + 1 < cap) {
        if (CFAbsoluteTimeGetCurrent() - start > 0.8) break;
        ssize_t n = read(fd, buf + got, cap - 1 - got);
        if (n > 0) {
            got += (size_t)n;
            if (memchr(buf, '\n', got)) break;
        } else {
            break;
        }
    }
    buf[got] = 0;
    return (int)got;
}

int bt_ctl_reply(int fd, const char *data, size_t len) {
    if (fd < 0) return -1;
    size_t off = 0;
    int ok = 0;
    while (off < len) {
        ssize_t w = send(fd, data + off, len - off, 0);
        if (w <= 0) { ok = -1; break; }
        off += (size_t)w;
    }
    close(fd);
    return ok;
}

static void bt_as_escape(char *dst, size_t cap, const char *src, size_t len) {
    size_t o = 0;
    for (size_t i = 0; i < len && o + 2 < cap; i++) {
        char c = src[i];
        if (c == '"' || c == '\\') { dst[o++] = '\\'; dst[o++] = c; }
        else if (c == '\n' || c == '\r' || c == '\t') { dst[o++] = ' '; }
        else { dst[o++] = c; }
    }
    dst[o] = 0;
}

int bt_notify(const char *title, size_t tlen, const char *msg, size_t mlen) {
    char et[256], em[1024], script[1600];
    bt_as_escape(et, sizeof(et), title, tlen);
    bt_as_escape(em, sizeof(em), msg, mlen);
    snprintf(script, sizeof(script), "display notification \"%s\" with title \"%s\"", em, et);
    pid_t p = fork();
    if (p == 0) {
        pid_t p2 = fork();
        if (p2 == 0) {
            for (int fd = 3; fd < 1024; fd++) close(fd);
            execl("/usr/bin/osascript", "osascript", "-e", script, (char *)NULL);
            _exit(1);
        }
        _exit(p2 > 0 ? 0 : 1);
    }
    if (p > 0) { int st = 0; waitpid(p, &st, 0); return 0; }
    return -1;
}


/* ---------- NSPasteboard clipboard bridge (automatic sync, echo suppressed) ---------- */
static int g_pb_ready = 0;
static NSInteger g_pb_serial = 0;
static NSString *g_pb_last_recv = nil;
static NSString *g_pb_last_sent = nil;

int bt_pb_init(void) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        g_pb_serial = pb.changeCount;
        NSString *t = [pb stringForType:NSPasteboardTypeString];
        g_pb_last_sent = (t.length > 0) ? [t copy] : @"";
        g_pb_last_recv = @"";
        g_pb_ready = 1;
        return 0;
    }
}

int bt_pb_poll(char *out, size_t cap) {
    @autoreleasepool {
        if (!g_pb_ready) bt_pb_init();
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        NSInteger cur = pb.changeCount;
        if (cur == g_pb_serial) return 0;
        g_pb_serial = cur;
        NSString *t = [pb stringForType:NSPasteboardTypeString];
        if (!t || t.length == 0) return 0;
        if ([t isEqualToString:g_pb_last_recv] || [t isEqualToString:g_pb_last_sent]) return 0;
        g_pb_last_sent = [t copy];
        g_pb_last_recv = @"";
        NSData *d = [t dataUsingEncoding:NSUTF8StringEncoding];
        size_t n = d.length < cap ? (size_t)d.length : cap;
        memcpy(out, d.bytes, n);
        return (int)n;
    }
}

int bt_pb_accept(const char *data, size_t len) {
    @autoreleasepool {
        if (!g_pb_ready) bt_pb_init();
        NSString *t = [[NSString alloc] initWithBytes:data length:len encoding:NSUTF8StringEncoding];
        if (!t) return -1;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        NSString *cur = [pb stringForType:NSPasteboardTypeString];
        if (cur && [cur isEqualToString:t]) return 0;
        g_pb_last_recv = [t copy];
        g_pb_last_sent = @"";
        [pb clearContents];
        [pb setString:t forType:NSPasteboardTypeString];
        g_pb_serial = pb.changeCount;
        return 1;
    }
}

int bt_pb_clear(void) {
    @autoreleasepool {
        if (!g_pb_ready) bt_pb_init();
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        g_pb_last_recv = @"";
        g_pb_last_sent = @"";
        g_pb_serial = pb.changeCount;
        return 1;
    }
}

static NSSound *g_ring_sound = nil;
int bt_ring_mac(void) {
    @autoreleasepool {
        if (g_ring_sound && [g_ring_sound isPlaying]) {
            [g_ring_sound stop];
            return 0;
        }
        g_ring_sound = [NSSound soundNamed:@"Ping"];
        if (!g_ring_sound) g_ring_sound = [NSSound soundNamed:@"Glass"];
        if (!g_ring_sound) g_ring_sound = [NSSound soundNamed:@"Tink"];
        [g_ring_sound play];
        return 0;
    }
}

/* ---------- KDE Connect payload side-channel: files (TLS server on send, client on receive) ---------- */
static int g_pl_listen_fd = -1;

long long bt_file_size(const char *path, size_t plen) {
    char buf[4096];
    if (plen >= sizeof(buf)) return -1;
    memcpy(buf, path, plen); buf[plen] = 0;
    FILE *f = fopen(buf, "rb");
    if (!f) return -1;
    fseek(f, 0, SEEK_END);
    long long sz = ftell(f);
    fclose(f);
    return sz >= 0 ? sz : -1;
}

int bt_payload_listen(void) {
    if (g_pl_listen_fd >= 0) { close(g_pl_listen_fd); g_pl_listen_fd = -1; }
    for (int port = 1739; port <= 1764; port++) {
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return -1;
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        struct sockaddr_in a;
        memset(&a, 0, sizeof(a));
        a.sin_family = AF_INET;
        a.sin_port = htons((uint16_t)port);
        a.sin_addr.s_addr = htonl(INADDR_ANY);
        if (bind(fd, (struct sockaddr *)&a, sizeof(a)) == 0 && listen(fd, 1) == 0) {
            g_pl_listen_fd = fd;
            return port;
        }
        close(fd);
    }
    return -1;
}

static int bt_fp_eq(const char *a, const char *b) {
    if (!a || !b || !a[0] || !b[0]) return 0;
    size_t la = strlen(a), lb = strlen(b);
    if (la != lb) return 0;
    for (size_t i = 0; i < la; i++) {
        char ca = a[i], cb = b[i];
        if (ca >= 'A' && ca <= 'Z') ca = (char)(ca + 32);
        if (cb >= 'A' && cb <= 'Z') cb = (char)(cb + 32);
        if (ca != cb) return 0;
    }
    return 1;
}

static int bt_ssl_write_all(SSLContextRef ctx, int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    while (off < len) {
        if (CFAbsoluteTimeGetCurrent() - start > 60.0) return -1;
        size_t w = 0;
        OSStatus st = SSLWrite(ctx, buf + off, len - off, &w);
        off += w;
        if (st == errSSLWouldBlock) {
            bt_wait_io(fd, POLLOUT, 200);
            continue;
        }
        if (st != noErr) return -1;
    }
    return 0;
}

static int bt_ssl_flush(SSLContextRef ctx, int fd) {
    for (int i = 0; i < 100; i++) {
        size_t w = 0;
        OSStatus st = SSLWrite(ctx, NULL, 0, &w);
        if (st == errSSLWouldBlock) { bt_wait_io(fd, POLLOUT, 100); continue; }
        if (st != noErr) return -1;
        break;
    }
    return 0;
}

static long long bt_payload_serve_impl(int listen_fd, const char *path, size_t plen, const char *want_fp, size_t fplen) {
    if (listen_fd < 0) return -1;
    char pbuf[4096], wbuf[256];
    if (plen >= sizeof(pbuf) || fplen >= sizeof(wbuf)) { close(listen_fd); return -2; }
    memcpy(pbuf, path, plen); pbuf[plen] = 0;
    memcpy(wbuf, want_fp, fplen); wbuf[fplen] = 0;

    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    int fd = -1;
    SSLContextRef ctx = NULL;
    while (CFAbsoluteTimeGetCurrent() - start < 30.0) {
        int remain_ms = (int)((30.0 - (CFAbsoluteTimeGetCurrent() - start)) * 1000.0);
        if (remain_ms < 0) remain_ms = 0;
        struct pollfd pfd;
        pfd.fd = listen_fd; pfd.events = POLLIN; pfd.revents = 0;
        int pr = poll(&pfd, 1, remain_ms);
        if (pr <= 0 || !(pfd.revents & POLLIN)) break;
        int cand = accept(listen_fd, NULL, NULL);
        if (cand < 0) continue;
        bt_set_common_opts(cand);
        int flags = fcntl(cand, F_GETFL, 0);
        fcntl(cand, F_SETFL, flags | O_NONBLOCK);
        SSLContextRef cctx = bt_new_tls(cand, 1);
        if (!cctx) { close(cand); continue; }
        OSStatus st = bt_drive_handshake(cctx, cand, 20000);
        if (st != noErr) { SSLClose(cctx); CFRelease(cctx); close(cand); continue; }
        char got[256];
        bt_peer_fp(cctx, got, sizeof(got));
        if (!bt_fp_eq(got, wbuf)) { SSLClose(cctx); CFRelease(cctx); close(cand); continue; }
        fd = cand;
        ctx = cctx;
        break;
    }
    close(listen_fd);
    if (fd < 0 || !ctx) return -3;

    int sndbuf = 1 << 20;
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));
    FILE *f = fopen(pbuf, "rb");
    if (!f) { SSLClose(ctx); CFRelease(ctx); close(fd); return -8; }
    fseek(f, 0, SEEK_END);
    long long fsize = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (fsize < 0) fsize = 0;
    uint8_t *chunk = (uint8_t *)malloc(262144);
    if (!chunk) { fclose(f); SSLClose(ctx); CFRelease(ctx); close(fd); return -8; }
    long long sent = 0;
    int failed = 0;
    while (sent < fsize) {
        long long left = fsize - sent;
        size_t want = left < 262144 ? (size_t)left : 262144;
        size_t n = fread(chunk, 1, want, f);
        if (n == 0) { failed = 1; break; }
        if (bt_ssl_write_all(ctx, fd, chunk, n) != 0) { failed = 1; break; }
        sent += (long long)n;
    }
    free(chunk);
    fclose(f);
    if (!failed) failed = bt_ssl_flush(ctx, fd) != 0;
    usleep(80000);
    SSLClose(ctx);
    shutdown(fd, SHUT_WR);
    struct pollfd endp = { fd, POLLIN, 0 };
    for (int i = 0; i < 20; i++) {
        if (poll(&endp, 1, 100) <= 0) break;
        char tmp[4096];
        if (read(fd, tmp, sizeof(tmp)) <= 0) break;
    }
    CFRelease(ctx);
    close(fd);
    return failed ? -9 : sent;
}

long long bt_payload_serve(const char *path, size_t plen, const char *want_fp, size_t fplen) {
    int lfd = g_pl_listen_fd;
    g_pl_listen_fd = -1;
    return bt_payload_serve_impl(lfd, path, plen, want_fp, fplen);
}

typedef struct {
    int listen_fd;
    char *path;
    size_t plen;
    char *fp;
    size_t fplen;
} BtServeJob;

static void bt_write_xfer_result(long long r, const char *path, size_t plen) {
    const char *slash = NULL;
    for (size_t i = 0; i < plen; i++) if (path[i] == '/') slash = path + i + 1;
    const char *base = slash ? slash : path;
    size_t blen = (size_t)((path + plen) - base);
    char clean[256]; size_t o = 0;
    for (size_t i = 0; i < blen && o + 1 < sizeof(clean); i++) {
        char c = base[i];
        clean[o++] = (c == '\t' || c == '\n' || c == '\r') ? ' ' : c;
    }
    clean[o] = 0;
    char line[512];
    if (r >= 0) snprintf(line, sizeof(line), "sent\t%lld\t%s\n", r, clean);
    else snprintf(line, sizeof(line), "failed\t%lld\t%s\n", r, clean);
    const char *home = getenv("HOME"); if (!home) home = "/tmp";
    char rpath[4096];
    snprintf(rpath, sizeof(rpath), "%s/.cache/btether/xfer_result", home);
    int tfd = open(rpath, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (tfd >= 0) {
        size_t l = strlen(line), off = 0;
        while (off < l) { ssize_t w = write(tfd, line + off, l - off); if (w <= 0) break; off += (size_t)w; }
        close(tfd);
    }
}

static void *bt_serve_thread(void *argp) {
    BtServeJob *job = (BtServeJob *)argp;
    long long r = bt_payload_serve_impl(job->listen_fd, job->path, job->plen, job->fp, job->fplen);
    bt_write_xfer_result(r, job->path, job->plen);
    free(job->path);
    free(job->fp);
    free(job);
    return NULL;
}

int bt_payload_serve_async(const char *path, size_t plen, const char *want_fp, size_t fplen) {
    if (g_pl_listen_fd < 0) return -1;
    BtServeJob *job = (BtServeJob *)malloc(sizeof(BtServeJob));
    if (!job) { close(g_pl_listen_fd); g_pl_listen_fd = -1; return -2; }
    job->listen_fd = g_pl_listen_fd;
    g_pl_listen_fd = -1;
    job->path = (char *)malloc(plen + 1);
    job->fp = (char *)malloc(fplen + 1);
    if (!job->path || !job->fp) { free(job->path); free(job->fp); free(job); close(job->listen_fd); return -2; }
    memcpy(job->path, path, plen); job->path[plen] = 0; job->plen = plen;
    memcpy(job->fp, want_fp, fplen); job->fp[fplen] = 0; job->fplen = fplen;
    pthread_t th;
    if (pthread_create(&th, NULL, bt_serve_thread, job) != 0) {
        close(job->listen_fd); free(job->path); free(job->fp); free(job);
        return -3;
    }
    pthread_detach(th);
    return 0;
}

int bt_xfer_poll(char *out, size_t cap) {
    if (cap == 0) return 0;
    out[0] = 0;
    const char *home = getenv("HOME"); if (!home) home = "/tmp";
    char rpath[4096];
    snprintf(rpath, sizeof(rpath), "%s/.cache/btether/xfer_result", home);
    int fd = open(rpath, O_RDONLY);
    if (fd < 0) return 0;
    ssize_t n = read(fd, out, cap - 1);
    close(fd);
    unlink(rpath);
    if (n <= 0) { out[0] = 0; return 0; }
    out[n] = 0;
    return (int)n;
}

long long bt_payload_fetch(const char *host, size_t hlen, int port, long long size,
                           const char *dest, size_t dlen, const char *want_fp, size_t fplen) {
    char hbuf[128], dbuf[4096], wbuf[256], tbuf[4200];
    if (hlen >= sizeof(hbuf) || dlen >= sizeof(dbuf) || fplen >= sizeof(wbuf) || size <= 0) return -1;
    memcpy(hbuf, host, hlen); hbuf[hlen] = 0;
    memcpy(dbuf, dest, dlen); dbuf[dlen] = 0;
    memcpy(wbuf, want_fp, fplen); wbuf[fplen] = 0;
    if (snprintf(tbuf, sizeof(tbuf), "%s.part.%d", dbuf, (int)getpid()) >= (int)sizeof(tbuf)) return -1;

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -2;
    bt_set_common_opts(fd);
    struct sockaddr_in a;
    memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET;
    a.sin_port = htons((uint16_t)port);
    if (bt_resolve_ipv4(hbuf, &a) != 0) { close(fd); return -3; }
    int fl0 = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, fl0 | O_NONBLOCK);
    int cr = connect(fd, (struct sockaddr *)&a, sizeof(a));
    if (cr != 0 && errno != EINPROGRESS) { close(fd); return -4; }
    if (cr != 0) {
        if (bt_wait_io(fd, POLLOUT, 8000) <= 0) { close(fd); return -4; }
        int soerr = 0; socklen_t sl = sizeof(soerr);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &sl) != 0 || soerr != 0) { close(fd); return -4; }
    }
    fcntl(fd, F_SETFL, fl0 | O_NONBLOCK);

    SSLContextRef ctx = bt_new_tls(fd, 0);
    if (!ctx) { close(fd); return -5; }
    OSStatus st = bt_drive_handshake(ctx, fd, 20000);
    if (st != noErr) { SSLClose(ctx); CFRelease(ctx); close(fd); return -6; }
    char got[256];
    bt_peer_fp(ctx, got, sizeof(got));
    if (!bt_fp_eq(got, wbuf)) { SSLClose(ctx); CFRelease(ctx); close(fd); return -7; }

    int tfd = open(tbuf, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (tfd < 0) { SSLClose(ctx); CFRelease(ctx); close(fd); return -8; }
    FILE *f = fdopen(tfd, "wb");
    if (!f) { close(tfd); unlink(tbuf); SSLClose(ctx); CFRelease(ctx); close(fd); return -8; }
    uint8_t chunk[65536];
    long long recvd = 0;
    int write_failed = 0;
    CFAbsoluteTime last_progress = CFAbsoluteTimeGetCurrent();
    while (recvd < size) {
        if (CFAbsoluteTimeGetCurrent() - last_progress > 90.0) break;
        size_t want = (size_t)((size - recvd) < (long long)sizeof(chunk) ? (size - recvd) : (long long)sizeof(chunk));
        size_t got_n = 0;
        OSStatus rs = SSLRead(ctx, chunk, want, &got_n);
        if (got_n > 0) {
            if (fwrite(chunk, 1, got_n, f) != got_n) { write_failed = 1; break; }
            recvd += (long long)got_n;
            last_progress = CFAbsoluteTimeGetCurrent();
            continue;
        }
        if (rs == errSSLWouldBlock || rs == errSSLPeerAuthCompleted) {
            if (bt_wait_io(fd, POLLIN, 5000) == 0) {
                if (CFAbsoluteTimeGetCurrent() - last_progress > 30.0) break;
            }
            continue;
        }
        if (rs == errSSLClosedGraceful) break;
        break;
    }
    int flush_ok = (fflush(f) == 0 && !write_failed);
    fclose(f);
    SSLClose(ctx); CFRelease(ctx); close(fd);
    if (write_failed || !flush_ok) { unlink(tbuf); return -11; }
    if (recvd != size) { unlink(tbuf); return recvd > 0 ? -10 : -9; }
    if (rename(tbuf, dbuf) != 0) { unlink(tbuf); return -12; }
    return recvd;
}

int bt_append_file(const char *path, size_t plen, const char *data, size_t dlen) {
    char buf[4096];
    if (plen >= sizeof(buf)) return -1;
    memcpy(buf, path, plen); buf[plen] = 0;
    int fd = open(buf, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0) return -2;
    size_t off = 0;
    while (off < dlen) {
        ssize_t w = write(fd, data + off, dlen - off);
        if (w <= 0) { close(fd); return -3; }
        off += (size_t)w;
    }
    close(fd);
    return (int)dlen;
}


/* ---------- File write, shell command capture ---------- */
int bt_write_file(const char *path, size_t plen, const char *data, size_t dlen) {
    char buf[4096], tmp[4200];
    if (plen >= sizeof(buf)) return -1;
    memcpy(buf, path, plen); buf[plen] = 0;
    snprintf(tmp, sizeof(tmp), "%s.tmp.%d", buf, (int)getpid());
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return -2;
    size_t off = 0;
    while (off < dlen) {
        ssize_t w = write(fd, data + off, dlen - off);
        if (w <= 0) { close(fd); unlink(tmp); return -3; }
        off += (size_t)w;
    }
    close(fd);
    if (rename(tmp, buf) != 0) { unlink(tmp); return -4; }
    return (int)dlen;
}

static int g_bt_cmd_exit = 0;
int bt_run_command_exit(void) { return g_bt_cmd_exit; }

int bt_run_command(const char *cmd, size_t clen, char *out, size_t cap) {
    char *c = (char *)malloc(clen + 1);
    if (!c) return -1;
    memcpy(c, cmd, clen); c[clen] = 0;
    FILE *p = popen(c, "r");
    free(c);
    if (!p) { g_bt_cmd_exit = -1; if (cap > 0) out[0] = 0; return -2; }
    size_t got = 0;
    char drain[4096];
    while (true) {
        if (cap > 1 && got + 1 < cap) {
            size_t n = fread(out + got, 1, cap - 1 - got, p);
            if (n == 0) break;
            got += n;
        } else {
            if (fread(drain, 1, sizeof(drain), p) == 0) break;
        }
    }
    int rc = pclose(p);
    if (rc >= 0 && WIFEXITED(rc)) g_bt_cmd_exit = WEXITSTATUS(rc);
    else g_bt_cmd_exit = -1;
    out[got] = 0;
    return (int)got;
}

/* ---------- Mac audio output (CoreAudio) ---------- */
static AudioDeviceID bt_default_output(void) {
    AudioObjectPropertyAddress addr = { kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 size = sizeof(dev);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, &size, &dev) != noErr) return kAudioObjectUnknown;
    return dev;
}

int bt_mac_volume_get(void) {
    AudioDeviceID dev = bt_default_output();
    if (dev == kAudioObjectUnknown) return -1;
    AudioObjectPropertyAddress addr = { kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain };
    Float32 v = 0; UInt32 size = sizeof(v);
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &v) != noErr) return -1;
    if (v < 0) v = 0; if (v > 1) v = 1;
    return (int)(v * 100.0f + 0.5f);
}

int bt_mac_muted_get(void) {
    AudioDeviceID dev = bt_default_output();
    if (dev == kAudioObjectUnknown) return -1;
    AudioObjectPropertyAddress addr = { kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain };
    UInt32 v = 0, size = sizeof(v);
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &v) != noErr) return -1;
    return v ? 1 : 0;
}

int bt_mac_volume_set(int volume, int muted, int do_vol, int do_mute) {
    AudioDeviceID dev = bt_default_output();
    if (dev == kAudioObjectUnknown) return -1;
    if (do_vol) {
        AudioObjectPropertyAddress addr = { kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain };
        if (volume < 0) volume = 0; if (volume > 100) volume = 100;
        Float32 v = (Float32)volume / 100.0f;
        AudioObjectSetPropertyData(dev, &addr, 0, NULL, sizeof(v), &v);
    }
    if (do_mute) {
        AudioObjectPropertyAddress addr = { kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain };
        UInt32 v = muted ? 1 : 0;
        AudioObjectSetPropertyData(dev, &addr, 0, NULL, sizeof(v), &v);
    }
    return 0;
}

int bt_mac_output_name(char *out, size_t cap) {
    if (cap == 0) return 0;
    out[0] = 0;
    AudioDeviceID dev = bt_default_output();
    if (dev == kAudioObjectUnknown) return 0;
    AudioObjectPropertyAddress addr = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef name = NULL; UInt32 size = sizeof(name);
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &name) != noErr || !name) return 0;
    NSString *s = (__bridge NSString *)name;
    const char *u = s.UTF8String ?: "Mac";
    size_t n = strlen(u);
    if (n >= cap) n = cap - 1;
    memcpy(out, u, n); out[n] = 0;
    CFRelease(name);
    return (int)n;
}

int bt_mac_is_playing(void) {
    AudioDeviceID dev = bt_default_output();
    if (dev == kAudioObjectUnknown) return 0;
    AudioObjectPropertyAddress addr = { kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 running = 0, size = sizeof(running);
    if (AudioObjectGetPropertyData(dev, &addr, 0, NULL, &size, &running) != noErr) return 0;
    return running ? 1 : 0;
}

int bt_mac_media_cmd(const char *action, size_t alen) {
    typedef int (*SendCmd)(uint32_t, CFDictionaryRef);
    static void *handle = NULL;
    static SendCmd send_cmd = NULL;
    if (!handle) {
        handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        if (handle) send_cmd = (SendCmd)dlsym(handle, "MRMediaRemoteSendCommand");
    }
    if (!send_cmd) return -1;
    char a[32];
    if (alen >= sizeof(a)) alen = sizeof(a) - 1;
    memcpy(a, action, alen); a[alen] = 0;
    uint32_t cmd = 99;
    if (!strcmp(a, "Play")) cmd = 0;
    else if (!strcmp(a, "Pause")) cmd = 1;
    else if (!strcmp(a, "PlayPause") || !strcmp(a, "Toggle")) cmd = 2;
    else if (!strcmp(a, "Stop")) cmd = 3;
    else if (!strcmp(a, "Next")) cmd = 4;
    else if (!strcmp(a, "Previous")) cmd = 5;
    if (cmd == 99) return -2;
    return send_cmd(cmd, NULL) ? 0 : -3;
}

/* ---------- Remote input (mousepad / keyboard / presenter) ---------- */
static int g_bt_left_down = 0;
static const CGKeyCode bt_special_map[33] = {
    0, kVK_Delete, kVK_Tab, kVK_Return, kVK_LeftArrow, kVK_UpArrow, kVK_RightArrow, kVK_DownArrow,
    kVK_PageUp, kVK_PageDown, kVK_Home, kVK_End, kVK_Return, kVK_ForwardDelete, kVK_Escape, 0, 0,
    kVK_Control, kVK_Option, kVK_Shift, kVK_Command,
    kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12
};

int bt_ax_trusted(void) { return AXIsProcessTrusted() ? 1 : 0; }
void bt_ax_prompt(void) {
    const void *keys[1] = { kAXTrustedCheckOptionPrompt };
    const void *vals[1] = { kCFBooleanTrue };
    CFDictionaryRef opts = CFDictionaryCreate(NULL, keys, vals, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (opts) { AXIsProcessTrustedWithOptions(opts); CFRelease(opts); }
}

static CGPoint bt_mouse_pos(void) {
    CGEventRef e = CGEventCreate(NULL);
    CGPoint p = e ? CGEventGetLocation(e) : CGPointZero;
    if (e) CFRelease(e);
    return p;
}
static void bt_post_mouse(CGEventType type, CGPoint p, CGMouseButton btn) {
    CGEventRef e = CGEventCreateMouseEvent(NULL, type, p, btn);
    if (e) { CGEventPost(kCGHIDEventTap, e); CFRelease(e); }
}
static void bt_post_key(CGKeyCode code, int down) {
    CGEventRef e = CGEventCreateKeyboardEvent(NULL, code, down);
    if (e) { CGEventPost(kCGHIDEventTap, e); CFRelease(e); }
}

int bt_mousepad(double dx, double dy, double x, double y, int has_xy,
                int single, int dbl, int middle, int right, int hold, int release, int scroll,
                int ctrl, int alt, int shift, int superk,
                const char *key, size_t klen, int special) {
    if (!AXIsProcessTrusted()) return -1;
    @autoreleasepool {
        CGPoint cur = bt_mouse_pos();
        if (single || dbl || middle || right || hold || release || scroll || (key && klen > 0) || (special > 0 && special < 33)) {
            if (single) {
                bt_post_mouse(kCGEventLeftMouseDown, cur, kCGMouseButtonLeft);
                bt_post_mouse(kCGEventLeftMouseUp, cur, kCGMouseButtonLeft);
                g_bt_left_down = 0;
            } else if (dbl) {
                bt_post_mouse(kCGEventLeftMouseDown, cur, kCGMouseButtonLeft);
                bt_post_mouse(kCGEventLeftMouseUp, cur, kCGMouseButtonLeft);
                for (int down = 1; down >= 0; down--) {
                    CGEventRef e = CGEventCreateMouseEvent(NULL, down ? kCGEventLeftMouseDown : kCGEventLeftMouseUp, cur, kCGMouseButtonLeft);
                    if (e) { CGEventSetIntegerValueField(e, kCGMouseEventClickState, 2); CGEventPost(kCGHIDEventTap, e); CFRelease(e); }
                }
                g_bt_left_down = 0;
            } else if (middle) {
                bt_post_mouse(kCGEventOtherMouseDown, cur, kCGMouseButtonCenter);
                bt_post_mouse(kCGEventOtherMouseUp, cur, kCGMouseButtonCenter);
            } else if (right) {
                bt_post_mouse(kCGEventRightMouseDown, cur, kCGMouseButtonRight);
                bt_post_mouse(kCGEventRightMouseUp, cur, kCGMouseButtonRight);
            } else if (hold) {
                bt_post_mouse(kCGEventLeftMouseDown, cur, kCGMouseButtonLeft);
                g_bt_left_down = 1;
            } else if (release) {
                bt_post_mouse(kCGEventLeftMouseUp, cur, kCGMouseButtonLeft);
                g_bt_left_down = 0;
            } else if (scroll) {
                CGEventRef e = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, (int32_t)dy, (int32_t)-dx);
                CGEventPost(kCGHIDEventTap, e ? e : NULL);
                if (e) CFRelease(e);
            } else if ((key && klen > 0) || (special > 0 && special < 33)) {
                if (ctrl) bt_post_key(kVK_Control, 1);
                if (alt) bt_post_key(kVK_Option, 1);
                if (shift) bt_post_key(kVK_Shift, 1);
                if (superk) bt_post_key(kVK_Command, 1);
                if (special > 0 && special < 33) {
                    CGKeyCode code = bt_special_map[special];
                    if (code) { bt_post_key(code, 1); bt_post_key(code, 0); }
                } else {
                    NSString *ks = [[NSString alloc] initWithBytes:key length:klen encoding:NSUTF8StringEncoding];
                    if (ks) {
                        NSUInteger n = ks.length;
                        for (NSUInteger i = 0; i < n; i++) {
                            UniChar ch = [ks characterAtIndex:i];
                            CGEventRef e = CGEventCreateKeyboardEvent(NULL, 0, true);
                            if (e) {
                                CGEventKeyboardSetUnicodeString(e, 1, &ch);
                                CGEventPost(kCGSessionEventTap, e);
                                CFRelease(e);
                            }
                        }
                    }
                }
                if (superk) bt_post_key(kVK_Command, 0);
                if (shift) bt_post_key(kVK_Shift, 0);
                if (alt) bt_post_key(kVK_Option, 0);
                if (ctrl) bt_post_key(kVK_Control, 0);
            }
        } else {
            CGPoint target = cur;
            if (dx != 0 || dy != 0) { target.x += dx; target.y += dy; }
            else if (has_xy) { target.x = x; target.y = y; }
            else return 0;
            if (g_bt_left_down) bt_post_mouse(kCGEventLeftMouseDragged, target, kCGMouseButtonLeft);
            else CGWarpMouseCursorPosition(target);
        }
    }
    return 0;
}


/* =========================================================================
 * Native lightweight menu-bar UI (lives in the Blood daemon process when
 * launched from btether.app). The SwiftUI helper app is only launched on
 * demand for the main window, so idle memory stays inside AppKit's floor.
 * ========================================================================= */

static NSImage *bt_sym(NSString *name, CGFloat pt, NSFontWeight weight, NSColor *color) {
    NSImage *base = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (!base) return nil;
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:pt weight:weight];
    NSImageSymbolConfiguration *col = [NSImageSymbolConfiguration configurationWithHierarchicalColor:color];
    cfg = [cfg configurationByApplyingConfiguration:col];
    return [base imageWithSymbolConfiguration:cfg];
}

static void bt_draw_text(NSString *text, NSPoint pt, CGFloat size, NSFontWeight weight, NSColor *color, CGFloat maxWidth) {
    if (!text.length) return;
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:size weight:weight],
        NSForegroundColorAttributeName: color,
        NSParagraphStyleAttributeName: ps
    };
    [text drawInRect:NSMakeRect(pt.x, pt.y, maxWidth, size * 1.35) withAttributes:attrs];
}

static void bt_draw_card(NSRect r, CGFloat radius) {
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius];
    [[NSColor.labelColor colorWithAlphaComponent:0.055] setFill];
    [p fill];
    [[NSColor.labelColor colorWithAlphaComponent:0.10] setStroke];
    p.lineWidth = 0.8;
    [p stroke];
}

static void bt_draw_circle_icon(NSString *symbol, NSPoint center, CGFloat radius, NSColor *tint, NSColor *bg, NSColor *fg, CGFloat pt) {
    NSBezierPath *c = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(center.x - radius, center.y - radius, radius * 2, radius * 2)];
    [bg setFill];
    [c fill];
    NSImage *img = bt_sym(symbol, pt, NSFontWeightSemibold, fg);
    if (img) {
        NSSize sz = img.size;
        [img drawInRect:NSMakeRect(center.x - sz.width / 2, center.y - sz.height / 2, sz.width, sz.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    }
}

@class BtPopoverView;
@class BtPopoverPanel;

@interface BTUI : NSObject <NSPopoverDelegate, UNUserNotificationCenterDelegate>
- (void)performUIKey:(NSString *)key;
- (void)sendCtl:(NSString *)cmd;
- (void)showPopover:(id)sender;
- (void)runStandalonePopoverAtX:(CGFloat)x topY:(CGFloat)topY;
- (void)refreshFromDaemon;
- (void)closePopoverAnimated;
@property (nonatomic, assign) BOOL closing;
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSPopover *popover;
@property (nonatomic, strong) id popoverGlobalMonitor;
@property (nonatomic, strong) id popoverLocalMonitor;
@property (nonatomic, strong) BtPopoverView *popoverView;
@property (nonatomic, strong) NSTask *popoverTask;
@property (nonatomic, strong) BtPopoverPanel *panel;
@property (nonatomic, assign) BOOL standalone;
@property (nonatomic, assign) CGFloat anchorX;
@property (nonatomic, assign) CGFloat anchorTopY;
@property (nonatomic, strong) NSString *lastSymbol;
@property (nonatomic, strong) NSString *lastArtPath;
@property (nonatomic, assign) BOOL active;
@property (nonatomic, assign) BOOL connected;
@property (nonatomic, assign) BOOL playing;
@property (nonatomic, strong) NSString *peerName;
@property (nonatomic, strong) NSString *peerIP;
@property (nonatomic, strong) NSString *batteryText;
@property (nonatomic, strong) NSString *signalText;
@property (nonatomic, strong) NSString *mediaTitleText;
@property (nonatomic, strong) NSString *mediaArtistText;
@property (nonatomic, strong) NSString *callWho;
@property (nonatomic, assign) int callState;
@property (nonatomic, assign) BOOL canLock;
@property (nonatomic, assign) BOOL hasState;
@end

@interface BtPopoverPanel : NSPanel
@end
@implementation BtPopoverPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface BtPopoverView : NSView
@property (nonatomic, weak) BTUI *controller;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSValue *> *hitRects;
@property (nonatomic, copy) NSString *hoverKey;
@end

@implementation BtPopoverView
- (BOOL)isFlipped { return YES; }
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) { _hitRects = [NSMutableDictionary dictionary]; }
    return self;
}
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *ta in self.trackingAreas) [self removeTrackingArea:ta];
    NSTrackingArea *area = [[NSTrackingArea alloc] initWithRect:self.bounds options:(NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect) owner:self userInfo:nil];
    [self addTrackingArea:area];
}
- (void)mouseMoved:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSString *found = nil;
    for (NSString *key in self.hitRects) {
        NSRect r = [self.hitRects[key] rectValue];
        if (NSPointInRect(p, r)) { found = key; break; }
    }
    if (found != self.hoverKey && ![found isEqualToString:self.hoverKey]) {
        self.hoverKey = found;
        [self setNeedsDisplay:YES];
    }
}
- (void)mouseExited:(NSEvent *)event {
    if (self.hoverKey) { self.hoverKey = nil; [self setNeedsDisplay:YES]; }
}
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (void)keyDown:(NSEvent *)event {
    if (event.keyCode == 53) { [self.controller closePopoverAnimated]; return; }
    [super keyDown:event];
}
- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    for (NSString *key in self.hitRects) {
        NSRect r = [self.hitRects[key] rectValue];
        if (NSPointInRect(p, r)) {
            [self.controller performUIKey:key];
            return;
        }
    }
}
- (void)drawRect:(NSRect)dirtyRect {
    BTUI *ui = self.controller;
    if (!ui) return;
    const CGFloat W = self.bounds.size.width;
    [self.hitRects removeAllObjects];
    NSColor *primary = NSColor.labelColor;
    NSColor *secondary = NSColor.secondaryLabelColor;
    NSColor *accent = NSColor.controlAccentColor;
    if (ui.standalone) {
        NSRect bg = NSInsetRect(self.bounds, 0.5, 0.5);
        NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:bg xRadius:14 yRadius:14];
        [[NSColor.windowBackgroundColor colorWithAlphaComponent:0.985] setFill];
        [bp fill];
        [[NSColor.labelColor colorWithAlphaComponent:0.14] setStroke];
        bp.lineWidth = 1.0;
        [bp stroke];
    }

    // Header
    bt_draw_text(@"btether", NSMakePoint(16, 11), 17, NSFontWeightBold, primary, 140);
    NSString *statusText = ui.connected ? @"Connected" : @"Not Connected";
    NSColor *stColor = ui.connected ? NSColor.systemGreenColor : secondary;
    NSDictionary *stAttrs = @{NSFontAttributeName:[NSFont systemFontOfSize:12 weight:NSFontWeightRegular], NSForegroundColorAttributeName:secondary};
    NSSize stSize = [statusText sizeWithAttributes:stAttrs];
    CGFloat sx = W - 16 - stSize.width;
    bt_draw_text(statusText, NSMakePoint(sx, 15), 12, NSFontWeightRegular, secondary, stSize.width + 2);
    [[stColor colorWithAlphaComponent:0.95] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(sx - 13, 20, 7, 7)] fill];

    CGFloat y = 40;

    // Call card
    if (ui.connected && ui.callState == 1) {
        NSRect card = NSMakeRect(12, y, W - 24, 44);
        NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:card xRadius:14 yRadius:14];
        [[NSColor.systemOrangeColor colorWithAlphaComponent:0.14] setFill]; [p fill];
        [[NSColor.systemOrangeColor colorWithAlphaComponent:0.30] setStroke]; p.lineWidth = 0.8; [p stroke];
        bt_draw_circle_icon(@"phone.arrow.down.left.fill", NSMakePoint(card.origin.x + 24, card.origin.y + 22), 15, nil, [NSColor.systemOrangeColor colorWithAlphaComponent:0.22], NSColor.systemOrangeColor, 14);
        NSString *who = ui.callWho.length ? [NSString stringWithFormat:@"Incoming call — %@", ui.callWho] : @"Incoming call";
        bt_draw_text(who, NSMakePoint(card.origin.x + 46, card.origin.y + 8), 12.5, NSFontWeightSemibold, primary, card.size.width - 150);
        bt_draw_text(@"Ringing on your phone", NSMakePoint(card.origin.x + 46, card.origin.y + 24), 10.5, NSFontWeightRegular, secondary, card.size.width - 150);
        NSRect muteR = NSMakeRect(card.origin.x + card.size.width - 94, card.origin.y + 10, 82, 24);
        NSBezierPath *mb = [NSBezierPath bezierPathWithRoundedRect:muteR xRadius:7 yRadius:7];
        [[NSColor.systemOrangeColor colorWithAlphaComponent:0.9] setFill]; [mb fill];
        bt_draw_text(@"Mute Ringer", NSMakePoint(muteR.origin.x + 9, muteR.origin.y + 4.5), 11.5, NSFontWeightSemibold, NSColor.whiteColor, 70);
        self.hitRects[@"mute"] = [NSValue valueWithRect:muteR];
        y += 54;
    }

    // Device card
    NSRect dev = NSMakeRect(12, y, W - 24, 126);
    bt_draw_card(dev, 16);
    NSRect iconBg = NSMakeRect(dev.origin.x + 12, dev.origin.y + 12, 38, 38);
    [[accent colorWithAlphaComponent:0.14] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:iconBg xRadius:10 yRadius:10] fill];
    NSImage *phoneImg = bt_sym(ui.connected ? @"iphone.gen3" : @"iphone.slash", 22, NSFontWeightRegular, accent);
    if (phoneImg) {
        NSSize ps = phoneImg.size;
        [phoneImg drawInRect:NSMakeRect(iconBg.origin.x + (38 - ps.width)/2, iconBg.origin.y + (38 - ps.height)/2, ps.width, ps.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    }
    bt_draw_text(ui.connected ? (ui.peerName.length ? ui.peerName : @"Phone") : @"Not Connected", NSMakePoint(dev.origin.x + 60, dev.origin.y + 13), 14.5, NSFontWeightSemibold, primary, dev.size.width - 74);
    NSMutableArray *bits = [NSMutableArray array];
    if (ui.connected) {
        if (ui.batteryText.length) [bits addObject:ui.batteryText];
        if (ui.signalText.length) [bits addObject:ui.signalText];
        if (!bits.count && ui.peerIP.length) [bits addObject:ui.peerIP];
    } else {
        [bits addObject:@"Waiting for your phone on Wi-Fi…"];
    }
    bt_draw_text([bits componentsJoinedByString:@"  ·  "], NSMakePoint(dev.origin.x + 60, dev.origin.y + 33), 11, NSFontWeightRegular, secondary, dev.size.width - 74);

    // Device actions
    NSMutableArray *actions = [NSMutableArray array];
    if (ui.connected) {
        [actions addObject:@[@"find", @"speaker.wave.3.fill", @"Find"]];
        [actions addObject:@[@"clip", @"doc.on.clipboard", @"Clipboard"]];
        [actions addObject:@[@"sendfiles", @"arrow.up.doc", @"Send Files"]];
        if (ui.canLock) [actions addObject:@[@"lock", @"lock.fill", @"Lock"]];
    }
    CGFloat actionTop = dev.origin.y + 62;
    if (actions.count) {
        CGFloat colW = (dev.size.width - 16) / (CGFloat)actions.count;
        for (NSUInteger i = 0; i < actions.count; i++) {
            NSArray *a = actions[i];
            NSPoint center = NSMakePoint(dev.origin.x + 8 + colW * (i + 0.5), actionTop + 19);
            NSString *key = a[0];
            BOOL hover = [self.hoverKey isEqualToString:key];
            NSColor *bg = [accent colorWithAlphaComponent:(hover ? 0.28 : 0.14)];
            bt_draw_circle_icon(a[1], center, 19, accent, bg, accent, 16);
            NSDictionary *lattrs = @{NSFontAttributeName:[NSFont systemFontOfSize:10 weight:NSFontWeightRegular], NSForegroundColorAttributeName:secondary};
            NSSize ls = [a[2] sizeWithAttributes:lattrs];
            bt_draw_text(a[2], NSMakePoint(center.x - ls.width/2, actionTop + 43), 10, NSFontWeightRegular, secondary, colW);
            self.hitRects[key] = [NSValue valueWithRect:NSMakeRect(center.x - colW/2, actionTop, colW, 64)];
        }
    } else {
        bt_draw_text(@"Waiting to connect…", NSMakePoint(dev.origin.x + 12, actionTop + 16), 11, NSFontWeightRegular, secondary, dev.size.width - 24);
    }
    y += dev.size.height + 10;

    // Now Playing card
    if (ui.connected && ui.mediaTitleText.length) {
        NSRect mc = NSMakeRect(12, y, W - 24, 62);
        bt_draw_card(mc, 14);
        NSRect artRect = NSMakeRect(mc.origin.x + 11, mc.origin.y + 11, 40, 40);
        NSImage *art = (ui.lastArtPath.length && [[NSFileManager defaultManager] fileExistsAtPath:ui.lastArtPath]) ? [[NSImage alloc] initWithContentsOfFile:ui.lastArtPath] : nil;
        [NSGraphicsContext saveGraphicsState];
        [[NSBezierPath bezierPathWithRoundedRect:artRect xRadius:7 yRadius:7] addClip];
        if (art) {
            [art drawInRect:artRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        } else {
            [[NSColor.labelColor colorWithAlphaComponent:0.08] setFill];
            NSRectFill(artRect);
            NSImage *note = bt_sym(@"music.note", 17, NSFontWeightMedium, secondary);
            if (note) [note drawInRect:NSMakeRect(artRect.origin.x + 12, artRect.origin.y + 11, note.size.width, note.size.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        }
        [NSGraphicsContext restoreGraphicsState];
        bt_draw_text(ui.mediaTitleText, NSMakePoint(mc.origin.x + 60, mc.origin.y + 12), 13, NSFontWeightMedium, primary, mc.size.width - 150);
        bt_draw_text(ui.mediaArtistText.length ? ui.mediaArtistText : @"Playing", NSMakePoint(mc.origin.x + 60, mc.origin.y + 31), 11, NSFontWeightRegular, secondary, mc.size.width - 150);
        NSPoint playC = NSMakePoint(mc.origin.x + mc.size.width - 68, mc.origin.y + 31);
        bt_draw_circle_icon(ui.playing ? @"pause.fill" : @"play.fill", playC, 15, accent, accent, NSColor.whiteColor, 13);
        self.hitRects[@"play"] = [NSValue valueWithRect:NSMakeRect(playC.x - 22, playC.y - 22, 44, 44)];
        NSPoint nextC = NSMakePoint(mc.origin.x + mc.size.width - 32, mc.origin.y + 31);
        bt_draw_circle_icon(@"forward.fill", nextC, 15, primary, [primary colorWithAlphaComponent:0.0], primary, 13);
        self.hitRects[@"next"] = [NSValue valueWithRect:NSMakeRect(nextC.x - 20, nextC.y - 20, 40, 40)];
        y += mc.size.height + 8;
    }

    // Menu rows
    NSArray *rows = @[
        @[@"open", @"macwindow", @"Open btether"],
        @[@"settings", @"gearshape", @"Open Settings / Window"],
        @[@"quit", @"power", @"Quit btether"]
    ];
    for (NSArray *row in rows) {
        NSRect rr = NSMakeRect(8, y, W - 16, 30);
        if ([self.hoverKey isEqualToString:row[0]]) {
            [[accent colorWithAlphaComponent:0.20] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:rr xRadius:7 yRadius:7] fill];
        }
        NSImage *ic = bt_sym(row[1], 13.5, NSFontWeightMedium, [self.hoverKey isEqualToString:row[0]] ? accent : primary);
        if (ic) [ic drawInRect:NSMakeRect(16, y + 8, ic.size.width, ic.size.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        bt_draw_text(row[2], NSMakePoint(40, y + 7), 13, NSFontWeightRegular, primary, W - 60);
        self.hitRects[row[0]] = [NSValue valueWithRect:rr];
        y += 31;
    }
    (void)y;
}
@end



static BTUI *g_bt_ui = nil;

@implementation BTUI
+ (instancetype)shared { if (!g_bt_ui) g_bt_ui = [[BTUI alloc] init]; return g_bt_ui; }

- (void)performUIKey:(NSString *)key {
    if ([key isEqualToString:@"find"]) [self sendCtl:@"ring"];
    else if ([key isEqualToString:@"clip"]) [self sendClipboard:nil];
    else if ([key isEqualToString:@"sendfiles"]) [self sendFiles:nil];
    else if ([key isEqualToString:@"lock"]) [self sendCtl:@"lock"];
    else if ([key isEqualToString:@"mute"]) [self sendCtl:@"mute"];
    else if ([key isEqualToString:@"play"]) [self sendCtl:@"media\ttoggle"];
    else if ([key isEqualToString:@"next"]) [self sendCtl:@"media\tnext"];
    else if ([key isEqualToString:@"open"]) { [self openMainWindow:nil]; [self closePopoverAnimated]; }
    else if ([key isEqualToString:@"settings"]) { [self openSettingsWindow:nil]; [self closePopoverAnimated]; }
    else if ([key isEqualToString:@"quit"]) { [self quitApp:nil]; [self closePopoverAnimated]; }
}

- (void)sendCtl:(NSString *)cmd {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return;
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        struct timeval tv = { 5, 0 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        struct sockaddr_in a; memset(&a, 0, sizeof(a));
        a.sin_family = AF_INET; a.sin_port = htons(17416); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0) {
            NSData *d = [[cmd stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
            send(fd, d.bytes, d.length, 0);
            char buf[1024];
            while (read(fd, buf, sizeof(buf)) > 0) {}
        }
        close(fd);
    });
}

- (void)launchHelperWithArgs:(NSArray<NSString *> *)args {
    NSString *helper = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"Contents/Library/Helpers/BtetherWindow.app"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:helper]) return;
    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
    if (args.count) cfg.arguments = args;
    [[NSWorkspace sharedWorkspace] openApplicationAtURL:[NSURL fileURLWithPath:helper] configuration:cfg completionHandler:nil];
}
- (void)openMainWindow:(id)sender { [self launchHelperWithArgs:@[]]; }
- (void)openSettingsWindow:(id)sender { [self launchHelperWithArgs:@[@"--section", @"settings"]]; }

// Banner click: open the main window at Notifications, where the newest OTP
// notification auto-expands to reveal its Copy Code dropdown.
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
    didReceiveNotificationResponse:(UNNotificationResponse *)response
             withCompletionHandler:(void (^)(void))completionHandler {
    [self launchHelperWithArgs:@[@"--section", @"notifications"]];
    completionHandler();
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    completionHandler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionSound);
}
- (void)quitApp:(id)sender {
    [self sendCtl:@"stop"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ exit(0); });
}
- (void)sendClipboard:(id)sender {
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    NSString *s = [pb stringForType:NSPasteboardTypeString];
    if (!s.length) return;
    [pb clearContents];
    [pb setString:s forType:NSPasteboardTypeString];
}
- (void)sendFiles:(id)sender {
    if (self.popover && self.popover.isShown) [self.popover performClose:nil];
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES; panel.canChooseDirectories = NO; panel.allowsMultipleSelection = YES; panel.prompt = @"Send";
    [NSApp activateIgnoringOtherApps:YES];
    if ([panel runModal] == NSModalResponseOK) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (NSURL *u in panel.URLs) {
                int fd = socket(AF_INET, SOCK_STREAM, 0);
                if (fd < 0) continue;
                struct timeval tv = { 10, 0 };
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                struct sockaddr_in a; memset(&a, 0, sizeof(a));
                a.sin_family = AF_INET; a.sin_port = htons(17416); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
                if (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0) {
                    NSData *d = [[NSString stringWithFormat:@"sendfile\t%@\n", u.path] dataUsingEncoding:NSUTF8StringEncoding];
                    send(fd, d.bytes, d.length, 0);
                    char buf[512]; while (read(fd, buf, sizeof(buf)) > 0) {}
                }
                close(fd);
            }
        });
    }
}

- (void)setupStatusItem {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    if (NSBundle.mainBundle.bundleIdentifier) {
        [UNUserNotificationCenter currentNotificationCenter].delegate = self;
    }
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSImage *sym = bt_sym(@"antenna.radiowaves.left.and.right", 15, NSFontWeightRegular, NSColor.labelColor);
    sym.template = YES;
    self.statusItem.button.image = sym;
    self.statusItem.button.toolTip = @"btether";
    self.statusItem.button.target = self;
    self.statusItem.button.action = @selector(showPopover:);
    self.lastSymbol = @"antenna.radiowaves.left.and.right";
    self.active = YES;
}

- (void)ensurePopover {
    if (self.popover) return;
    CGFloat h = [self preferredHeight];
    self.popoverView = [[BtPopoverView alloc] initWithFrame:NSMakeRect(0, 0, 344.0, h)];
    self.popoverView.controller = self;
    NSViewController *vc = [[NSViewController alloc] initWithNibName:nil bundle:nil];
    vc.view = self.popoverView;
    self.popover = [[NSPopover alloc] init];
    self.popover.contentViewController = vc;
    // ApplicationDefined + our own monitors below: Transient dismissal is
    // unreliable for an accessory app driven by a custom event pump (it may
    // never become active), which is how the old helper panel got stuck open.
    self.popover.behavior = NSPopoverBehaviorApplicationDefined;
    self.popover.animates = YES;
    self.popover.delegate = self;
    self.popover.contentSize = NSMakeSize(344.0, h);
}

- (void)showPopover:(id)sender {
    // Real in-process NSPopover: anchored to the status item, dismissed by
    // AppKit on outside click / Esc (Transient). Created lazily on first
    // show and released in popoverDidClose so idle memory stays lean.
    // (Previously this spawned a helper process with a hand-positioned panel,
    // file-based toggle/close polling — looked wrong and got stuck.)
    fprintf(stderr, "[btether] showPopover called shown=%d buttonFrame=%s\n", (self.popover && self.popover.isShown) ? 1 : 0,
            self.statusItem.button.window ? NSStringFromRect(self.statusItem.button.window.frame).UTF8String : "(no window)");
    if (self.popover && self.popover.isShown) {
        [self.popover performClose:nil];
        return;
    }
    [self ensurePopover];
    [self refreshPopover];
    self.statusItem.button.highlighted = YES;
    [self.popover showRelativeToRect:self.statusItem.button.bounds ofView:self.statusItem.button preferredEdge:NSRectEdgeMinY];
    [self.popoverView setNeedsDisplay:YES];
    [self installPopoverMonitors];
}

- (void)removePopoverMonitors {
    if (self.popoverGlobalMonitor) { [NSEvent removeMonitor:self.popoverGlobalMonitor]; self.popoverGlobalMonitor = nil; }
    if (self.popoverLocalMonitor) { [NSEvent removeMonitor:self.popoverLocalMonitor]; self.popoverLocalMonitor = nil; }
}

- (void)installPopoverMonitors {
    [self removePopoverMonitors];
    __weak BTUI *weakSelf = self;
    self.popoverGlobalMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown) handler:^(NSEvent *event) {
        BTUI *s = weakSelf;
        if (!s || !s.popover.isShown) return;
        NSPoint p = NSEvent.mouseLocation;  // screen coords, bottom-left origin
        CGFloat screenH = NSScreen.mainScreen.frame.size.height;
        if (p.y > screenH - 46.0) return;  // menu-bar strip: status-item clicks toggle via showPopover:
        NSWindow *pw = s.popover.contentViewController.view.window;
        if (pw && !NSPointInRect(p, pw.frame)) {
            dispatch_async(dispatch_get_main_queue(), ^{ [s closePopoverAnimated]; });
        }
    }];
    self.popoverLocalMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskKeyDown) handler:^NSEvent *(NSEvent *event) {
        BTUI *s = weakSelf;
        if (!s || !s.popover.isShown) return event;
        if (event.type == NSEventTypeKeyDown && event.keyCode == 53) {
            dispatch_async(dispatch_get_main_queue(), ^{ [s closePopoverAnimated]; });
            return nil;
        }
        if (event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeRightMouseDown) {
            NSPoint p = event.window ? [event.window convertPointToScreen:event.locationInWindow] : NSEvent.mouseLocation;
            CGFloat screenH = NSScreen.mainScreen.frame.size.height;
            if (p.y > screenH - 46.0) return event;  // status-item click: toggle handled by showPopover:
            NSWindow *pw = s.popover.contentViewController.view.window;
            if (pw && !NSPointInRect(p, pw.frame)) {
                dispatch_async(dispatch_get_main_queue(), ^{ [s closePopoverAnimated]; });
            }
        }
        return event;
    }];
}

- (CGFloat)preferredHeight {
    CGFloat h = 40.0 + 136.0 + 93.0 + 8.0;
    if (self.connected && self.callState == 1) h += 54.0;
    if (self.connected && self.mediaTitleText.length > 0) h += 70.0;
    return h;
}

- (void)refreshPopover {
    if (!self.popoverView) return;
    CGFloat h = [self preferredHeight];
    NSRect vf = NSMakeRect(0, 0, 344.0, h);
    [self.popoverView setFrame:vf];
    [self.popoverView setNeedsDisplay:YES];
    [self.popoverView displayIfNeeded];
    if (self.standalone && self.panel) {
        NSRect f = NSMakeRect(self.anchorX - 172.0, self.anchorTopY - h, 344.0, h);
        [self.panel setFrame:f display:YES];
    } else if (self.popover) {
        if (fabs(self.popover.contentSize.width - 344.0) > 0.5 || fabs(self.popover.contentSize.height - h) > 0.5) {
            self.popover.contentSize = NSMakeSize(344.0, h);
        }
    }
}

- (void)updateUI {
    if (!self.active) return;
    NSString *sym0 = self.connected ? @"antenna.radiowaves.left.and.right" : @"iphone.slash";
    if (self.statusItem && ![self.lastSymbol isEqualToString:sym0]) {
        self.lastSymbol = sym0;
        NSImage *bar0 = bt_sym(sym0, 15, NSFontWeightRegular, NSColor.labelColor);
        bar0.template = YES;
        self.statusItem.button.image = bar0;
    }
    if (!self.popoverView) return;
    [self refreshPopover];
}

- (void)popoverDidClose:(NSNotification *)notification {
    fprintf(stderr, "[btether] popoverDidClose\n");
    [self removePopoverMonitors];
    if (self.statusItem) self.statusItem.button.highlighted = NO;
    if (!self.standalone) {
        // Tear down so the popover/view are freed while idle; recreated lazily on next show.
        self.popover = nil;
        self.popoverView = nil;
    }
}

- (NSString *)ctlRequest:(NSString *)req {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return @"";
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval tv = { 1, 200000 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in a; memset(&a, 0, sizeof(a));
    a.sin_family = AF_INET; a.sin_port = htons(17416); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&a, sizeof(a)) != 0) { close(fd); return @""; }
    NSData *d = [[req stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    send(fd, d.bytes, d.length, 0);
    NSMutableData *out = [NSMutableData data];
    char buf[4096];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) [out appendBytes:buf length:(size_t)n];
    close(fd);
    return [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] ?: @"";
}

- (void)loadSnapshot {
    NSString *snapPath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/popover_snapshot.tsv"];
    NSString *raw = [NSString stringWithContentsOfFile:snapPath encoding:NSUTF8StringEncoding error:nil];
    if (!raw.length) return;
    NSMutableDictionary *kv = [NSMutableDictionary dictionary];
    for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
        NSRange r = [line rangeOfString:@"\t"];
        if (r.location != NSNotFound) kv[[line substringToIndex:r.location]] = [line substringFromIndex:r.location + 1];
    }
    self.connected = [kv[@"connected"] intValue] != 0;
    self.peerName = kv[@"peer_name"] ?: @"";
    self.peerIP = kv[@"peer_ip"] ?: @"";
    self.batteryText = kv[@"battery"] ?: @"";
    self.signalText = kv[@"signal"] ?: @"";
    self.mediaTitleText = kv[@"media_title"] ?: @"";
    self.mediaArtistText = kv[@"media_artist"] ?: @"";
    self.playing = [kv[@"media_playing"] intValue] != 0;
    self.lastArtPath = kv[@"media_art"] ?: @"";
    self.callWho = kv[@"call_who"] ?: @"";
    self.callState = [kv[@"call_state"] intValue];
    self.canLock = [kv[@"can_lock"] intValue] != 0;
    self.hasState = YES;
}

- (void)closePopoverAnimated {
    if (!self.standalone) {
        if (self.popover && self.popover.isShown) [self.popover performClose:nil];
        return;
    }
    if (!self.panel || self.closing) { [NSApp terminate:nil]; return; }
    self.closing = YES;
    self.panel.ignoresMouseEvents = YES;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.12;
        self.panel.animator.alphaValue = 0.0;
    } completionHandler:^{
        NSString *pidPath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/popover.pid"];
        [[NSFileManager defaultManager] removeItemAtPath:pidPath error:nil];
        [NSApp terminate:nil];
    }];
}

- (void)refreshFromDaemon {
    NSString *statusRaw = [self ctlRequest:@"status"];
    NSString *stateRaw = [self ctlRequest:@"state"];
    NSArray<NSString *> *slines = [statusRaw componentsSeparatedByString:@"\n"];
    BOOL newConnected = slines.count > 0 && [slines[0] hasPrefix:@"connected"];
    NSMutableDictionary *kv = [NSMutableDictionary dictionary];
    for (NSString *line in slines) {
        NSRange r = [line rangeOfString:@"\t"];
        if (r.location != NSNotFound) kv[[line substringToIndex:r.location]] = [line substringFromIndex:r.location + 1];
    }
    for (NSString *line in [stateRaw componentsSeparatedByString:@"\n"]) {
        NSRange r = [line rangeOfString:@"\t"];
        if (r.location != NSNotFound) kv[[line substringToIndex:r.location]] = [line substringFromIndex:r.location + 1];
    }
    NSString *newPeerName = kv[@"peer_name"] ?: @"";
    NSString *newPeerIP = kv[@"peer_ip"] ?: @"";
    NSString *newBattery = kv[@"battery"] ?: @"";
    NSString *sig = kv[@"signal"] ?: @"";
    NSString *newSignal = @"";
    if (sig.length) {
        NSArray *sp = [sig componentsSeparatedByString:@" "];
        newSignal = sp.count ? sp[0] : sig;
    }
    NSString *newTitle = kv[@"media_title"] ?: @"";
    NSString *newArtist = kv[@"media_artist"] ?: @"";
    BOOL newPlaying = [kv[@"media_playing"] isEqualToString:@"true"];
    NSString *newArt = kv[@"media_art"] ?: @"";
    NSString *newCallWho = kv[@"call_who"] ?: @"";
    NSString *call = kv[@"call"] ?: @"";
    int newCallState = [call isEqualToString:@"ringing"] ? 1 : ([call isEqualToString:@"talking"] ? 2 : 0);
    NSString *caps = kv[@"peer_incoming_caps"] ?: @"";
    BOOL newCanLock = [caps containsString:@"kdeconnect.lock.request"];
    BOOL changed = !self.hasState || newConnected != self.connected ||
        ![newPeerName isEqualToString:self.peerName] || ![newPeerIP isEqualToString:self.peerIP] ||
        ![newBattery isEqualToString:self.batteryText] || ![newSignal isEqualToString:self.signalText] ||
        ![newTitle isEqualToString:self.mediaTitleText] || ![newArtist isEqualToString:self.mediaArtistText] ||
        newPlaying != self.playing || ![newArt isEqualToString:self.lastArtPath] ||
        ![newCallWho isEqualToString:self.callWho] || newCallState != self.callState || newCanLock != self.canLock;
    if (!changed) return;
    self.hasState = YES;
    self.connected = newConnected;
    self.peerName = newPeerName;
    self.peerIP = newPeerIP;
    self.batteryText = newBattery;
    self.signalText = newSignal;
    self.mediaTitleText = newTitle;
    self.mediaArtistText = newArtist;
    self.playing = newPlaying;
    self.lastArtPath = newArt;
    self.callWho = newCallWho;
    self.callState = newCallState;
    self.canLock = newCanLock;
    [self updateUI];
}

- (void)timerTick:(NSTimer *)timer {
    [self refreshFromDaemon];
}


- (void)runStandalonePopoverAtX:(CGFloat)x topY:(CGFloat)topY {
    self.standalone = YES;
    self.anchorX = x;
    self.anchorTopY = topY;
    self.active = YES;
    NSString *pidPath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/popover.pid"];
    [[NSString stringWithFormat:@"%d", getpid()] writeToFile:pidPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    self.popoverView = [[BtPopoverView alloc] initWithFrame:NSMakeRect(0, 0, 344, 320)];
    self.popoverView.controller = self;
    [self loadSnapshot];
    if (!self.hasState) [self refreshFromDaemon];
    [self updateUI];
    CGFloat h = [self preferredHeight];
    [self.popoverView setFrame:NSMakeRect(0, 0, 344.0, h)];
    NSRect f = NSMakeRect(x - 172.0, topY - h, 344.0, h);
    self.panel = [[BtPopoverPanel alloc] initWithContentRect:f styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    self.panel.opaque = NO;
    self.panel.backgroundColor = NSColor.clearColor;
    self.panel.hasShadow = YES;
    self.panel.level = NSStatusWindowLevel;
    self.panel.animationBehavior = NSWindowAnimationBehaviorNone;
    self.panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    self.panel.contentView = self.popoverView;
    [self.popoverView setFrame:NSMakeRect(0, 0, 344.0, h)];
    [self.panel setFrame:f display:YES];
    self.panel.delegate = self;
    __weak BTUI *weakSelf = self;
    NSEvent *mon = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown) handler:^(NSEvent *event) {
        BTUI *strong = weakSelf;
        if (!strong || !strong.panel) return;
        NSPoint p = NSEvent.mouseLocation;
        CGFloat screenH = NSScreen.mainScreen.frame.size.height;
        if (p.y > screenH - 46.0) return; // menu-bar/status-item clicks are toggled by the main process
        if (!NSPointInRect(p, strong.panel.frame)) {
            dispatch_async(dispatch_get_main_queue(), ^{ [strong closePopoverAnimated]; });
        }
    }];
    (void)mon;
    self.panel.alphaValue = 0.0;
    [self.panel orderFrontRegardless];
    [self.panel makeKeyWindow];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = 0.12;
        self.panel.animator.alphaValue = 1.0;
    } completionHandler:nil];
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(timerTick:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    NSTimer *closeTimer = [NSTimer timerWithTimeInterval:0.06 target:self selector:@selector(checkCloseRequest:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:closeTimer forMode:NSRunLoopCommonModes];
}

- (void)checkCloseRequest:(NSTimer *)timer {
    NSString *closePath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/popover.close"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:closePath]) {
        [[NSFileManager defaultManager] removeItemAtPath:closePath error:nil];
        [timer invalidate];
        [self closePopoverAnimated];
    }
}

- (void)processAlerts {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/alerts.tsv"];
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    if (!attrs || [attrs[NSFileSize] unsignedLongLongValue] == 0) return;
    if (NSBundle.mainBundle.bundleIdentifier == nil) return;
    NSString *raw = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!raw.length) return;
    [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSString *exe = NSBundle.mainBundle.executablePath;
    if (!exe.length) return;
    for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
        if (!line.length) continue;
        NSArray<NSString *> *parts = [line componentsSeparatedByString:@"\t"];
        if (parts.count < 2) continue;
        NSString *title = parts[1].length ? parts[1] : @"btether";
        NSString *body = parts.count > 2 ? [[parts subarrayWithRange:NSMakeRange(2, parts.count - 2)] componentsJoinedByString:@"\t"] : @"";
        NSTask *t = [[NSTask alloc] init];
        t.executableURL = [NSURL fileURLWithPath:exe];
        t.arguments = @[@"--notify", title, body ?: @""];
        t.standardOutput = [NSFileHandle fileHandleWithNullDevice];
        t.standardError = [NSFileHandle fileHandleWithNullDevice];
        t.terminationHandler = ^(NSTask *task) {};
        [t launchAndReturnError:nil];
    }
}

- (void)pump {
    if (!self.active) return;
    int n = 0;
    while (n < 40) {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:[NSDate distantPast] inMode:NSDefaultRunLoopMode dequeue:YES];
        if (!e) break;
        [NSApp sendEvent:e];
        n++;
    }
    [NSApp updateWindows];
    static CFAbsoluteTime lastAlertCheck = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - lastAlertCheck > 0.35) { lastAlertCheck = now; [self processAlerts]; }
}
@end

int bt_ui_init(const char *name, size_t nlen) {
    if (!NSBundle.mainBundle.bundleIdentifier) return 0;
    @autoreleasepool {
        if (freopen("/tmp/btether.log", "a", stdout)) { dup2(STDOUT_FILENO, STDERR_FILENO); setvbuf(stdout, NULL, _IOLBF, 0); }
        [NSApp sharedApplication];
        BTUI *ui = [BTUI shared];
        [ui setupStatusItem];
        return 1;
    }
}

int bt_ui_update(int connected, const char *peer, size_t peer_len, const char *ip, size_t ip_len,
                 const char *battery, size_t bat_len, int charging,
                 const char *signal, size_t sig_len,
                 const char *title, size_t tlen, const char *artist, size_t alen, int playing,
                 const char *art, size_t art_len,
                 const char *callwho, size_t cwlen, int callstate, int canlock) {
    if (!g_bt_ui || !g_bt_ui.active) return 0;
    @autoreleasepool {
        BTUI *ui = g_bt_ui;
        ui.connected = connected != 0;
        ui.peerName = peer && peer_len ? [[NSString alloc] initWithBytes:peer length:peer_len encoding:NSUTF8StringEncoding] : @"";
        ui.peerIP = ip && ip_len ? [[NSString alloc] initWithBytes:ip length:ip_len encoding:NSUTF8StringEncoding] : @"";
        NSString *b = battery && bat_len ? [[NSString alloc] initWithBytes:battery length:bat_len encoding:NSUTF8StringEncoding] : @"";
        ui.batteryText = b.length ? [NSString stringWithFormat:@"%@%@", b, charging ? @" ⚡" : @""] : @"";
        ui.signalText = signal && sig_len ? [[NSString alloc] initWithBytes:signal length:sig_len encoding:NSUTF8StringEncoding] : @"";
        ui.mediaTitleText = title && tlen ? [[NSString alloc] initWithBytes:title length:tlen encoding:NSUTF8StringEncoding] : @"";
        ui.mediaArtistText = artist && alen ? [[NSString alloc] initWithBytes:artist length:alen encoding:NSUTF8StringEncoding] : @"";
        ui.playing = playing != 0;
        NSString *artPath = art && art_len ? [[NSString alloc] initWithBytes:art length:art_len encoding:NSUTF8StringEncoding] : @"";
        if (![ui.lastArtPath isEqualToString:artPath]) ui.lastArtPath = artPath;
        ui.callWho = callwho && cwlen ? [[NSString alloc] initWithBytes:callwho length:cwlen encoding:NSUTF8StringEncoding] : @"";
        ui.callState = callstate;
        ui.canLock = canlock != 0;
        [ui updateUI];
        return 1;
    }
}

int bt_ui_pump(void) {
    if (!g_bt_ui || !g_bt_ui.active) return 0;
    @autoreleasepool {
        [g_bt_ui pump];
    }
    return 1;
}

int bt_popover_run(double x, double top_y) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp finishLaunching];
        BTUI *ui = [BTUI shared];
        [ui runStandalonePopoverAtX:(CGFloat)x topY:(CGFloat)top_y];
        [NSApp run];
        NSString *pidPath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/popover.pid"];
        NSString *closePath = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/popover.close"];
        [[NSFileManager defaultManager] removeItemAtPath:pidPath error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:closePath error:nil];
    }
    return 0;
}


int bt_post_native_notification(const char *title, size_t tlen, const char *msg, size_t mlen) {
    @autoreleasepool {
        if (!NSBundle.mainBundle.bundleIdentifier) return -2;
        UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
        NSString *t = title && tlen ? [[NSString alloc] initWithBytes:title length:tlen encoding:NSUTF8StringEncoding] : @"btether";
        NSString *m = msg && mlen ? [[NSString alloc] initWithBytes:msg length:mlen encoding:NSUTF8StringEncoding] : @"";
        __block BOOL allowed = NO;
        __block BOOL done = NO;
        [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
            if (settings.authorizationStatus == UNAuthorizationStatusAuthorized || settings.authorizationStatus == UNAuthorizationStatusProvisional) {
                allowed = YES;
                done = YES;
            } else if (settings.authorizationStatus == UNAuthorizationStatusNotDetermined) {
                [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound) completionHandler:^(BOOL granted, NSError *error) {
                    allowed = granted;
                    done = YES;
                }];
            } else {
                done = YES;
            }
        }];
        NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:8.0];
        while (!done && [limit timeIntervalSinceNow] > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        if (!allowed) return -3;
        UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
        content.title = t.length ? t : @"btether";
        content.body = m;
        content.sound = [UNNotificationSound defaultSound];
        UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:[NSString stringWithFormat:@"bt-%.0f", [NSDate.date timeIntervalSince1970] * 1000.0] content:content trigger:nil];
        __block BOOL added = NO;
        __block BOOL addDone = NO;
        [center addNotificationRequest:req withCompletionHandler:^(NSError *error) {
            added = (error == nil);
            addDone = YES;
            NSString *line = [NSString stringWithFormat:@"notify %@: %@\n", error ? @"error" : @"ok", error ? error.localizedDescription : t];
            FILE *f = fopen("/tmp/btether-notify.log", "a");
            if (f) { fputs(line.UTF8String, f); fclose(f); }
        }];
        NSDate *limit2 = [NSDate dateWithTimeIntervalSinceNow:3.0];
        while (!addDone && [limit2 timeIntervalSinceNow] > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        return added ? 0 : -4;
    }
}


/* ---------- One-time verification code detection (Tether OneTimeCode rules) ---------- */
int bt_find_otp(const char *text, size_t tlen, char *out, size_t cap) {
    if (!text || tlen == 0 || cap < 2) return 0;
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytes:text length:tlen encoding:NSUTF8StringEncoding];
        if (!s.length) return 0;
        NSString *lower = s.lowercaseString;
        NSArray<NSString *> *keywords = @[@"code", @"otp", @"verification", @"verify", @"passcode", @"password", @"pin",
            @"one-time", @"one time", @"2fa", @"two-factor", @"authentication", @"security",
            @"login", @"log in", @"log-in", @"sign in", @"sign-in", @"signin", @"confirm"];
        NSMutableArray<NSNumber *> *keyPos = [NSMutableArray array];
        for (NSString *kw in keywords) {
            NSRange search = NSMakeRange(0, lower.length);
            while (search.length > 0) {
                NSRange r = [lower rangeOfString:kw options:0 range:search];
                if (r.location == NSNotFound) break;
                [keyPos addObject:@(r.location)];
                NSUInteger next = r.location + r.length;
                if (next >= lower.length) break;
                search = NSMakeRange(next, lower.length - next);
            }
        }
        if (!keyPos.count) return 0;

        NSMutableArray<NSDictionary *> *cands = [NSMutableArray array];
        NSRegularExpression *p1 = [NSRegularExpression regularExpressionWithPattern:@"\\b[A-Z]{1,3}-(\\d{4,8})\\b" options:0 error:nil];
        for (NSTextCheckingResult *m in [p1 matchesInString:s options:0 range:NSMakeRange(0, s.length)]) {
            NSRange g = [m rangeAtIndex:1];
            if (g.location != NSNotFound) [cands addObject:@{@"code":[s substringWithRange:g], @"pos":@(m.range.location)}];
        }
        NSRegularExpression *p2 = [NSRegularExpression regularExpressionWithPattern:@"(?<![\\d.,:/])(\\d{3})[ -](\\d{3})(?![\\d:/%]|[.,]\\d)" options:0 error:nil];
        for (NSTextCheckingResult *m in [p2 matchesInString:s options:0 range:NSMakeRange(0, s.length)]) {
            NSRange a = [m rangeAtIndex:1], b = [m rangeAtIndex:2];
            if (a.location != NSNotFound && b.location != NSNotFound) {
                NSString *code = [[s substringWithRange:a] stringByAppendingString:[s substringWithRange:b]];
                [cands addObject:@{@"code":code, @"pos":@(m.range.location)}];
            }
        }
        NSRegularExpression *p3 = [NSRegularExpression regularExpressionWithPattern:@"(?<![\\d.,:/\\-])\\d{4,8}(?![\\d:/%]|[.,]\\d)" options:0 error:nil];
        NSArray<NSString *> *currency = @[@"rs", @"rs.", @"inr", @"₹", @"$", @"usd", @"eur", @"€", @"£", @"gbp"];
        for (NSTextCheckingResult *m in [p3 matchesInString:s options:0 range:NSMakeRange(0, s.length)]) {
            NSString *digits = [s substringWithRange:m.range];
            if (digits.length == 4) {
                NSInteger y = digits.integerValue;
                if (y >= 1950 && y <= 2099) continue;
            }
            NSUInteger start = m.range.location;
            NSUInteger preStart = start > 5 ? start - 5 : 0;
            NSString *prefix = [[s substringWithRange:NSMakeRange(preStart, start - preStart)] lowercaseString];
            prefix = [prefix stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            BOOL amount = NO;
            for (NSString *cur in currency) if ([prefix hasSuffix:cur]) { amount = YES; break; }
            if (amount) continue;
            [cands addObject:@{@"code":digits, @"pos":@(start)}];
        }
        if (!cands.count) return 0;
        NSDictionary *best = nil;
        NSUInteger bestDist = NSUIntegerMax;
        for (NSDictionary *c in cands) {
            NSInteger pos = [c[@"pos"] integerValue];
            NSUInteger minDist = NSUIntegerMax;
            for (NSNumber *kp in keyPos) {
                NSInteger d = labs((NSInteger)kp.integerValue - pos);
                if ((NSUInteger)d < minDist) minDist = (NSUInteger)d;
            }
            if (!best || minDist < bestDist || (minDist == bestDist && pos < [best[@"pos"] integerValue])) {
                best = c;
                bestDist = minDist;
            }
        }
        if (!best) return 0;
        NSString *code = best[@"code"];
        const char *u = code.UTF8String;
        if (!u) return 0;
        size_t n = strlen(u);
        if (n + 1 > cap) n = cap - 1;
        memcpy(out, u, n);
        out[n] = 0;
        return (int)n;
    }
}
