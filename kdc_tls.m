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
    if (inet_pton(AF_INET, ipbuf, &addr.sin_addr) != 1) {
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
        if (bt_wait_io(fd, POLLOUT, 2000) <= 0) { close(fd); return -3; }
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
    if (inet_pton(AF_INET, hbuf, &a.sin_addr) != 1) { close(fd); return -3; }
    int fl0 = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, fl0 | O_NONBLOCK);
    int cr = connect(fd, (struct sockaddr *)&a, sizeof(a));
    if (cr != 0 && errno != EINPROGRESS) { close(fd); return -4; }
    if (cr != 0) {
        if (bt_wait_io(fd, POLLOUT, 2500) <= 0) { close(fd); return -4; }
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

@interface BtMenuRow : NSButton
@property (strong) NSColor *hoverColor;
@end
@implementation BtMenuRow
- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *ta in self.trackingAreas) [self removeTrackingArea:ta];
    NSTrackingArea *area = [[NSTrackingArea alloc] initWithRect:self.bounds options:(NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect) owner:self userInfo:nil];
    [self addTrackingArea:area];
}
- (void)mouseEntered:(NSEvent *)event {
    self.layer.backgroundColor = [NSColor.controlAccentColor colorWithAlphaComponent:0.18].CGColor;
}
- (void)mouseExited:(NSEvent *)event {
    self.layer.backgroundColor = [NSColor.clearColor CGColor];
}
@end

@interface BTUI : NSObject <UNUserNotificationCenterDelegate, NSPopoverDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSPopover *popover;
@property (nonatomic, strong) NSView *rootView;
@property (nonatomic, strong) NSTextField *statusLabel;
@property (nonatomic, strong) NSView *statusDot;
@property (nonatomic, strong) NSTextField *deviceLabel;
@property (nonatomic, strong) NSTextField *metaLabel;
@property (nonatomic, strong) NSImageView *deviceIcon;
@property (nonatomic, strong) NSView *deviceCard;
@property (nonatomic, strong) NSView *callCard;
@property (nonatomic, strong) NSTextField *callWhoLabel;
@property (nonatomic, strong) NSView *mediaCard;
@property (nonatomic, strong) NSImageView *artView;
@property (nonatomic, strong) NSTextField *mediaTitle;
@property (nonatomic, strong) NSTextField *mediaArtist;
@property (nonatomic, strong) NSButton *playButton;
@property (nonatomic, strong) NSButton *lockButton;
@property (nonatomic, strong) NSView *lockColumn;
@property (nonatomic, strong) NSStackView *rootStack;
@property (nonatomic, assign) BOOL active;
@property (nonatomic, assign) BOOL connected;
@property (nonatomic, assign) BOOL playing;
@property (nonatomic, assign) BOOL notificationsReady;
@property (nonatomic, assign) BOOL authRequested;
@property (nonatomic, strong) NSString *lastArtPath;
@property (nonatomic, strong) NSString *lastSymbol;
@property (nonatomic, strong) NSString *peerName;
@property (nonatomic, strong) NSString *peerIP;
@property (nonatomic, strong) NSString *batteryText;
@property (nonatomic, strong) NSString *signalText;
@property (nonatomic, strong) NSString *mediaTitleText;
@property (nonatomic, strong) NSString *mediaArtistText;
@property (nonatomic, strong) NSString *callWho;
@property (nonatomic, assign) int callState;
@property (nonatomic, assign) BOOL canLock;
@end

static BTUI *g_bt_ui = nil;

static NSTextField *bt_label(NSString *text, CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *l = [NSTextField labelWithString:text];
    l.font = [NSFont systemFontOfSize:size weight:weight];
    l.textColor = color;
    l.lineBreakMode = NSLineBreakByTruncatingTail;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}

static NSButton *bt_icon_button(NSString *symbol, CGFloat size, NSColor *tint, id target, SEL action, NSString *tooltip) {
    NSButton *b = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:tooltip] target:target action:action];
    b.bordered = NO;
    b.imagePosition = NSImageOnly;
    b.contentTintColor = tint;
    b.toolTip = tooltip;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b.widthAnchor constraintEqualToConstant:size].active = YES;
    [b.heightAnchor constraintEqualToConstant:size].active = YES;
    return b;
}

static NSView *bt_card(NSStackView *content, CGFloat radius) {
    NSVisualEffectView *card = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
    card.material = NSVisualEffectMaterialPopover;
    card.blendingMode = NSVisualEffectBlendingModeWithinWindow;
    card.state = NSVisualEffectStateActive;
    card.wantsLayer = YES;
    card.layer.cornerRadius = radius;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.borderWidth = 0.7;
    card.layer.borderColor = [NSColor.labelColor colorWithAlphaComponent:0.09].CGColor;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:12],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-12],
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:11],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-11],
    ]];
    return card;
}

@implementation BTUI

+ (instancetype)shared {
    if (!g_bt_ui) g_bt_ui = [[BTUI alloc] init];
    return g_bt_ui;
}

- (void)sendCtl:(NSString *)cmd {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return;
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        struct timeval tv = { 5, 0 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        struct sockaddr_in a;
        memset(&a, 0, sizeof(a));
        a.sin_family = AF_INET;
        a.sin_port = htons(17416);
        a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0) {
            NSData *d = [[cmd stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
            send(fd, d.bytes, d.length, 0);
            char buf[4096];
            while (read(fd, buf, sizeof(buf)) > 0) {}
        }
        close(fd);
    });
}

- (void)openMainWindow:(id)sender {
    NSString *helper = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"Contents/Library/Helpers/BtetherWindow.app"];
    NSURL *url = [NSURL fileURLWithPath:helper];
    if ([[NSFileManager defaultManager] fileExistsAtPath:helper]) {
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:url configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
    }
}

- (void)openSettingsWindow:(id)sender {
    NSString *helper = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"Contents/Library/Helpers/BtetherWindow.app"];
    NSURL *url = [NSURL fileURLWithPath:helper];
    if ([[NSFileManager defaultManager] fileExistsAtPath:helper]) {
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.arguments = @[@"--section", @"settings"];
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:url configuration:cfg completionHandler:nil];
    }
}

- (void)quitApp:(id)sender {
    [self sendCtl:@"stop"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        exit(0);
    });
}

- (void)findPhone:(id)sender { [self sendCtl:@"ring"]; }
- (void)sendClipboard:(id)sender {
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    NSString *s = [pb stringForType:NSPasteboardTypeString];
    if (s.length == 0) return;
    [pb clearContents];
    [pb setString:s forType:NSPasteboardTypeString];
}
- (void)sendFiles:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = YES;
    panel.prompt = @"Send";
    [NSApp activateIgnoringOtherApps:YES];
    if ([panel runModal] == NSModalResponseOK) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (NSURL *u in panel.URLs) {
                NSString *cmd = [@"sendfile\t" stringByAppendingString:u.path];
                int fd = socket(AF_INET, SOCK_STREAM, 0);
                if (fd < 0) continue;
                struct timeval tv = { 70, 0 };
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
            }
        });
    }
}
- (void)muteRinger:(id)sender { [self sendCtl:@"mute"]; }
- (void)lockPhone:(id)sender { [self sendCtl:@"lock"]; }
- (void)mediaToggle:(id)sender { [self sendCtl:@"media\ttoggle"]; }
- (void)mediaNext:(id)sender { [self sendCtl:@"media\tnext"]; }

- (void)requestNotificationAuth {
    if (self.authRequested) return;
    if (NSBundle.mainBundle.bundleIdentifier == nil) return;
    self.authRequested = YES;
    UNUserNotificationCenter *c = [UNUserNotificationCenter currentNotificationCenter];
    c.delegate = self;
    [c requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound) completionHandler:^(BOOL granted, NSError *err) {
        self.notificationsReady = YES;
    }];
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center willPresentNotification:(UNNotification *)notification withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    completionHandler(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionSound);
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center didReceiveNotificationResponse:(UNNotificationResponse *)response withCompletionHandler:(void (^)(void))completionHandler {
    completionHandler();
}

- (void)showPopover:(id)sender {
    if (self.popover.isShown) {
        [self.popover performClose:nil];
        return;
    }
    if (!self.rootView) [self buildUI];
    if (!self.popover) {
        self.popover = [[NSPopover alloc] init];
        self.popover.behavior = NSPopoverBehaviorTransient;
        self.popover.animates = YES;
        NSViewController *vc = [[NSViewController alloc] init];
        vc.view = self.rootView;
        self.popover.contentViewController = vc;
        self.popover.delegate = self;
    }
    [self updateUI];
    [self layoutPopover];
    [NSApp activateIgnoringOtherApps:YES];
    [self.popover showRelativeToRect:self.statusItem.button.bounds ofView:self.statusItem.button preferredEdge:NSRectEdgeMaxY];
}

- (void)setupStatusItem {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSImage *sym = [NSImage imageWithSystemSymbolName:@"antenna.radiowaves.left.and.right" accessibilityDescription:@"btether"];
    sym.template = YES;
    self.statusItem.button.image = sym;
    self.statusItem.button.toolTip = @"btether";
    self.statusItem.button.target = self;
    self.statusItem.button.action = @selector(showPopover:);
    self.active = YES;
}

- (void)buildUI {
    self.rootView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 344, 400)];
    self.rootStack = [[NSStackView alloc] init];
    self.rootStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    self.rootStack.alignment = NSLayoutAttributeLeading;
    self.rootStack.spacing = 10;
    self.rootStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.rootView addSubview:self.rootStack];
    [NSLayoutConstraint activateConstraints:@[
        [self.rootStack.leadingAnchor constraintEqualToAnchor:self.rootView.leadingAnchor constant:12],
        [self.rootStack.trailingAnchor constraintEqualToAnchor:self.rootView.trailingAnchor constant:-12],
        [self.rootStack.topAnchor constraintEqualToAnchor:self.rootView.topAnchor constant:12],
        [self.rootStack.bottomAnchor constraintEqualToAnchor:self.rootView.bottomAnchor constant:-12],
        [self.rootView.widthAnchor constraintEqualToConstant:344],
    ]];

    // Header
    NSStackView *header = [NSStackView stackViewWithViews:@[]];
    header.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    header.alignment = NSLayoutAttributeCenterY;
    header.distribution = NSStackViewDistributionFill;
    header.translatesAutoresizingMaskIntoConstraints = NO;
    NSTextField *brand = bt_label(@"btether", 17, NSFontWeightBold, NSColor.labelColor);
    self.statusDot = [[NSView alloc] init];
    self.statusDot.wantsLayer = YES;
    self.statusDot.layer.cornerRadius = 4;
    self.statusDot.translatesAutoresizingMaskIntoConstraints = NO;
    [self.statusDot.widthAnchor constraintEqualToConstant:8].active = YES;
    [self.statusDot.heightAnchor constraintEqualToConstant:8].active = YES;
    self.statusLabel = bt_label(@"Not Connected", 12, NSFontWeightRegular, NSColor.secondaryLabelColor);
    [header addArrangedSubview:brand];
    [header addArrangedSubview:[NSView new]];
    [header addArrangedSubview:self.statusDot];
    [header addArrangedSubview:self.statusLabel];
    [header setCustomSpacing:6 afterView:self.statusDot];
    [self.rootStack addArrangedSubview:header];
    [header.widthAnchor constraintEqualToAnchor:self.rootStack.widthAnchor].active = YES;

    // Call card (only shown while ringing)
    self.callWhoLabel = bt_label(@"", 12, NSFontWeightMedium, NSColor.labelColor);
    NSButton *muteBtn = [NSButton buttonWithTitle:@"Mute Ringer" target:self action:@selector(muteRinger:)];
    muteBtn.bezelStyle = NSBezelStyleRounded;
    muteBtn.controlSize = NSControlSizeSmall;
    NSStackView *callRow = [NSStackView stackViewWithViews:@[
        bt_icon_button(@"phone.arrow.down.left.fill", 20, NSColor.systemOrangeColor, nil, NULL, @"Incoming call"),
        self.callWhoLabel,
        [NSView new],
        muteBtn
    ]];
    callRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    callRow.alignment = NSLayoutAttributeCenterY;
    callRow.spacing = 8;
    self.callCard = bt_card(callRow, 14);
    [self.rootStack addArrangedSubview:self.callCard];
    [self.callCard.widthAnchor constraintEqualToAnchor:self.rootStack.widthAnchor].active = YES;
    self.callCard.hidden = YES;

    // Device card
    self.deviceIcon = [[NSImageView alloc] init];
    self.deviceIcon.image = [NSImage imageWithSystemSymbolName:@"iphone.gen3" accessibilityDescription:@"Phone"];
    self.deviceIcon.contentTintColor = NSColor.controlAccentColor;
    self.deviceIcon.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:25 weight:NSFontWeightLight];
    self.deviceIcon.translatesAutoresizingMaskIntoConstraints = NO;
    [self.deviceIcon.widthAnchor constraintEqualToConstant:30].active = YES;
    [self.deviceIcon.heightAnchor constraintEqualToConstant:38].active = YES;
    self.deviceLabel = bt_label(@"Phone", 14, NSFontWeightSemibold, NSColor.labelColor);
    self.metaLabel = bt_label(@"Waiting for phone…", 11, NSFontWeightRegular, NSColor.secondaryLabelColor);
    NSStackView *devText = [NSStackView stackViewWithViews:@[self.deviceLabel, self.metaLabel]];
    devText.orientation = NSUserInterfaceLayoutOrientationVertical;
    devText.alignment = NSLayoutAttributeLeading;
    devText.spacing = 2;
    NSStackView *devTop = [NSStackView stackViewWithViews:@[self.deviceIcon, devText, [NSView new]]];
    devTop.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    devTop.alignment = NSLayoutAttributeCenterY;
    devTop.spacing = 10;
    [self.deviceIcon.widthAnchor constraintEqualToConstant:30].active = YES;

    NSStackView *actions = [NSStackView stackViewWithViews:@[]];
    actions.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    actions.distribution = NSStackViewDistributionFillEqually;
    actions.spacing = 4;
    NSButton *find = bt_icon_button(@"speaker.wave.3.fill", 34, NSColor.controlAccentColor, self, @selector(findPhone:), @"Find Phone");
    NSButton *clip = bt_icon_button(@"doc.on.clipboard", 34, NSColor.controlAccentColor, self, @selector(sendClipboard:), @"Send Clipboard");
    NSButton *send = bt_icon_button(@"arrow.up.doc", 34, NSColor.controlAccentColor, self, @selector(sendFiles:), @"Send Files");
    self.lockButton = bt_icon_button(@"lock.fill", 34, NSColor.controlAccentColor, self, @selector(lockPhone:), @"Lock Phone");
    for (NSButton *b in @[find, clip, send, self.lockButton]) {
        b.wantsLayer = YES;
        b.layer.cornerRadius = 17;
        b.layer.backgroundColor = [NSColor.controlAccentColor colorWithAlphaComponent:0.13].CGColor;
        [actions addArrangedSubview:b];
    }
    NSStackView *deviceContent = [NSStackView stackViewWithViews:@[devTop, actions]];
    deviceContent.orientation = NSUserInterfaceLayoutOrientationVertical;
    deviceContent.spacing = 10;
    self.deviceCard = bt_card(deviceContent, 16);
    [self.rootStack addArrangedSubview:self.deviceCard];
    [self.deviceCard.widthAnchor constraintEqualToAnchor:self.rootStack.widthAnchor].active = YES;
    [devTop.widthAnchor constraintEqualToAnchor:deviceContent.widthAnchor].active = YES;
    [actions.widthAnchor constraintEqualToAnchor:deviceContent.widthAnchor].active = YES;

    // Now Playing card
    self.artView = [[NSImageView alloc] init];
    self.artView.imageScaling = NSImageScaleAxesIndependently;
    self.artView.wantsLayer = YES;
    self.artView.layer.cornerRadius = 7;
    self.artView.layer.masksToBounds = YES;
    self.artView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.artView.widthAnchor constraintEqualToConstant:40].active = YES;
    [self.artView.heightAnchor constraintEqualToConstant:40].active = YES;
    self.mediaTitle = bt_label(@"", 13, NSFontWeightMedium, NSColor.labelColor);
    self.mediaArtist = bt_label(@"", 11, NSFontWeightRegular, NSColor.secondaryLabelColor);
    NSStackView *mediaText = [NSStackView stackViewWithViews:@[self.mediaTitle, self.mediaArtist]];
    mediaText.orientation = NSUserInterfaceLayoutOrientationVertical;
    mediaText.alignment = NSLayoutAttributeLeading;
    mediaText.spacing = 1;
    self.playButton = bt_icon_button(@"play.fill", 28, NSColor.whiteColor, self, @selector(mediaToggle:), @"Play/Pause");
    self.playButton.wantsLayer = YES;
    self.playButton.layer.cornerRadius = 14;
    self.playButton.layer.backgroundColor = NSColor.controlAccentColor.CGColor;
    NSButton *nextBtn = bt_icon_button(@"forward.fill", 24, NSColor.labelColor, self, @selector(mediaNext:), @"Next");
    NSStackView *mediaRow = [NSStackView stackViewWithViews:@[self.artView, mediaText, [NSView new], self.playButton, nextBtn]];
    mediaRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    mediaRow.alignment = NSLayoutAttributeCenterY;
    mediaRow.spacing = 8;
    self.mediaCard = bt_card(mediaRow, 14);
    [self.rootStack addArrangedSubview:self.mediaCard];
    [self.mediaCard.widthAnchor constraintEqualToAnchor:self.rootStack.widthAnchor].active = YES;
    self.mediaCard.hidden = YES;

    // Menu rows
    NSStackView *rows = [[NSStackView alloc] init];
    rows.orientation = NSUserInterfaceLayoutOrientationVertical;
    rows.alignment = NSLayoutAttributeLeading;
    rows.spacing = 1;
    rows.translatesAutoresizingMaskIntoConstraints = NO;
    NSArray *rowDefs = @[
        @[@"macwindow", @"Open btether", NSStringFromSelector(@selector(openMainWindow:))],
        @[@"gearshape", @"Open Settings / Window", NSStringFromSelector(@selector(openSettingsWindow:))],
        @[@"power", @"Quit btether", NSStringFromSelector(@selector(quitApp:))]
    ];
    for (NSArray *def in rowDefs) {
        BtMenuRow *row = [BtMenuRow buttonWithTitle:def[1] target:self action:NSSelectorFromString(def[2])];
        row.bordered = NO;
        row.alignment = NSLayoutAttributeLeft;
        row.image = [NSImage imageWithSystemSymbolName:def[0] accessibilityDescription:def[1]];
        row.imagePosition = NSImageLeading;
        row.contentTintColor = NSColor.labelColor;
        row.font = [NSFont systemFontOfSize:13 weight:NSFontWeightRegular];
        row.wantsLayer = YES;
        row.layer.cornerRadius = 7;
        row.translatesAutoresizingMaskIntoConstraints = NO;
        [row.heightAnchor constraintEqualToConstant:28].active = YES;
        [rows addArrangedSubview:row];
        [row.widthAnchor constraintEqualToAnchor:rows.widthAnchor].active = YES;
    }
    [self.rootStack addArrangedSubview:rows];
    [rows.widthAnchor constraintEqualToAnchor:self.rootStack.widthAnchor].active = YES;
    [self updateUI];
}

- (void)popoverDidClose:(NSNotification *)notification {
    [self releasePopoverUI];
}

- (void)releasePopoverUI {
    self.popover = nil;
    self.rootView = nil;
    self.rootStack = nil;
    self.statusLabel = nil;
    self.statusDot = nil;
    self.deviceLabel = nil;
    self.metaLabel = nil;
    self.deviceIcon = nil;
    self.deviceCard = nil;
    self.callCard = nil;
    self.callWhoLabel = nil;
    self.mediaCard = nil;
    self.artView = nil;
    self.mediaTitle = nil;
    self.mediaArtist = nil;
    self.playButton = nil;
    self.lockButton = nil;
}

- (void)layoutPopover {
    if (!self.rootView) return;
    [self.rootView layoutSubtreeIfNeeded];
    NSSize fitting = [self.rootView fittingSize];
    NSSize sz = NSMakeSize(344, MAX(140, fitting.height));
    self.rootView.frame = NSMakeRect(0, 0, sz.width, sz.height);
    if (self.popover) self.popover.contentSize = sz;
}

- (void)updateUI {
    if (!self.active) return;
    NSString *sym0 = self.connected ? @"antenna.radiowaves.left.and.right" : @"iphone.slash";
    if (![self.lastSymbol isEqualToString:sym0]) {
        self.lastSymbol = sym0;
        NSImage *bar0 = [NSImage imageWithSystemSymbolName:sym0 accessibilityDescription:@"btether"];
        bar0.template = YES;
        self.statusItem.button.image = bar0;
    }
    if (!self.rootView) return;
    self.statusLabel.stringValue = self.connected ? @"Connected" : @"Not Connected";
    self.statusDot.layer.backgroundColor = (self.connected ? NSColor.systemGreenColor : NSColor.secondaryLabelColor).CGColor;
    self.deviceLabel.stringValue = self.connected ? (self.peerName.length ? self.peerName : @"Phone") : @"Not Connected";
    if (self.connected) {
        NSMutableArray *bits = [NSMutableArray array];
        if (self.batteryText.length) [bits addObject:self.batteryText];
        if (self.signalText.length) [bits addObject:self.signalText];
        self.metaLabel.stringValue = bits.count ? [bits componentsJoinedByString:@"  ·  "] : self.peerIP;
        self.deviceIcon.image = [NSImage imageWithSystemSymbolName:@"iphone.gen3" accessibilityDescription:@"Phone"];
    } else {
        self.metaLabel.stringValue = @"Waiting for your phone on Wi-Fi…";
        self.deviceIcon.image = [NSImage imageWithSystemSymbolName:@"iphone.slash" accessibilityDescription:@"Phone offline"];
    }
    self.lockButton.hidden = !(self.connected && self.canLock);
    self.callCard.hidden = !(self.connected && self.callState == 1);
    if (self.callState == 1) {
        self.callWhoLabel.stringValue = self.callWho.length ? [NSString stringWithFormat:@"Incoming call — %@", self.callWho] : @"Incoming call";
    }
    BOOL hasMedia = self.connected && self.mediaTitleText.length > 0;
    self.mediaCard.hidden = !hasMedia;
    if (hasMedia) {
        self.mediaTitle.stringValue = self.mediaTitleText;
        self.mediaArtist.stringValue = self.mediaArtistText.length ? self.mediaArtistText : @"Playing";
        self.playButton.image = [NSImage imageWithSystemSymbolName:(self.playing ? @"pause.fill" : @"play.fill") accessibilityDescription:@"Play/Pause"];
        if (self.lastArtPath.length && [[NSFileManager defaultManager] fileExistsAtPath:self.lastArtPath]) {
            NSImage *art = [[NSImage alloc] initWithContentsOfFile:self.lastArtPath];
            if (art) self.artView.image = art;
            else self.artView.image = [NSImage imageWithSystemSymbolName:@"music.note" accessibilityDescription:@"Music"];
        } else {
            self.artView.image = [NSImage imageWithSystemSymbolName:@"music.note" accessibilityDescription:@"Music"];
        }
    }
    if (self.popover && self.popover.isShown) [self layoutPopover];
}

- (void)processAlerts {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@".cache/btether/alerts.tsv"];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
    if (!attrs || [attrs[NSFileSize] unsignedLongLongValue] == 0) return;
    if (NSBundle.mainBundle.bundleIdentifier == nil) return;
    if (!self.notificationsReady) { [self requestNotificationAuth]; return; }
    NSString *raw = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!raw.length) return;
    [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
        if (!line.length) continue;
        NSArray<NSString *> *parts = [line componentsSeparatedByString:@"\t"];
        if (parts.count < 2) continue;
        NSString *ident = parts[0];
        NSString *title = parts[1];
        NSString *body = parts.count > 2 ? [[parts subarrayWithRange:NSMakeRange(2, parts.count - 2)] componentsJoinedByString:@"\t"] : @"";
        if (!title.length) title = @"btether";
        UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
        content.title = title;
        content.body = body ?: @"";
        content.sound = [UNNotificationSound defaultSound];
        UNTimeIntervalNotificationTrigger *trig = [UNTimeIntervalNotificationTrigger triggerWithTimeInterval:0.1 repeats:NO];
        UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:[NSString stringWithFormat:@"bt-%@-%f", ident, [NSDate.date timeIntervalSince1970]] content:content trigger:trig];
        [center addNotificationRequest:req withCompletionHandler:nil];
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
    if (self.rootView && self.popover && !self.popover.isShown) {
        [self releasePopoverUI];
        [NSApp updateWindows];
    }
    static CFAbsoluteTime lastAlertCheck = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - lastAlertCheck > 0.35) {
        lastAlertCheck = now;
        [self processAlerts];
    }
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
