package com.vedantdadhich.btether;

import android.content.Context;
import android.content.SharedPreferences;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.Principal;
import java.security.PrivateKey;
import java.security.SecureRandom;
import java.security.cert.CertificateException;
import java.security.cert.X509Certificate;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Enumeration;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Set;

import javax.net.ssl.KeyManager;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLServerSocket;
import javax.net.ssl.SSLSocket;
import javax.net.ssl.TrustManager;
import javax.net.ssl.X509KeyManager;
import javax.net.ssl.X509TrustManager;

/**
 * TLS transport for the phone side of the KDE Connect v8 protocol with role inversion:
 *
 *   Mac  (TCP initiator) == TLS server
 *   Phone (TCP acceptor) == TLS client
 *
 * Wire sequence for every accepted TCP connection on port 1716:
 *   1. Mac sends its identity JSON as one plaintext line (pre-TLS).
 *   2. Phone reads exactly that line (byte-by-byte, nothing over-read), then wraps the
 *      accepted socket with SSLSocket in client mode and runs the TLS handshake as the client.
 *   3. Phone sends its own kdeconnect.identity JSON over TLS.
 *   4. Newline-delimited JSON packets flow in both directions.
 *
 * The phone certificate/key comes from AndroidKeyStore (see Identity). The Mac certificate is
 * pinned: if prefs key "mac_fp" is set it must match; when empty, the first successfully
 * handshaken Mac certificate is remembered as the pin (trust on first use, clearable in Setup).
 * Later connections must present exactly that pinned certificate.
 */
public final class Transport {
    private static final String TAG = "btether-transport";
    public static final int PORT = 1716;
    private static final int HANDSHAKE_TIMEOUT_MS = 12000;
    private static final int MAX_PLAINTEXT_LINE = 64 * 1024;
    private static final String DEVICE_NAME = BtetherService.DEVICE_NAME;

    private static final String[] INCOMING_CAPABILITIES = {
            "kdeconnect.pair",
            "kdeconnect.ping",
            "kdeconnect.clipboard",
            "kdeconnect.notification.request",
            "kdeconnect.notification.reply",
            "kdeconnect.mpris.request",
            "kdeconnect.findmyphone.request",
            "kdeconnect.share.request"
    };
    private static final String[] OUTGOING_CAPABILITIES = {
            "kdeconnect.pair",
            "kdeconnect.ping",
            "kdeconnect.clipboard",
            "kdeconnect.notification",
            "kdeconnect.battery",
            "kdeconnect.mpris",
            "kdeconnect.share.request"
    };

    public interface Listener {
        void onListening(int port);

        void onListenError(String message);

        void onConnected(String peerAddress, String peerFingerprint);

        void onDisconnected();

        /** Called on the connection reader thread for every newline-delimited packet from the Mac. */
        void onPacket(String line);
    }

    private final Context app;
    private final Listener listener;
    private final Object lock = new Object();

    private volatile boolean running;
    private ServerSocket serverSocket;
    private Thread acceptThread;
    private DatagramSocket discoverySocket;
    private Thread discoveryThread;
    private volatile Connection active;

    public Transport(Context ctx, Listener listener) {
        this.app = ctx.getApplicationContext();
        this.listener = listener;
    }

    public int getPort() {
        return PORT;
    }

    public boolean isListening() {
        synchronized (lock) {
            return running && serverSocket != null && !serverSocket.isClosed();
        }
    }

    public boolean isConnected() {
        Connection c = active;
        return c != null && !c.closed;
    }

    public void start() {
        synchronized (lock) {
            if (running) return;
            running = true;
        }
        acceptThread = new Thread(this::acceptLoop, "btether-accept");
        acceptThread.setDaemon(true);
        acceptThread.start();
        discoveryThread = new Thread(this::discoveryLoop, "btether-discovery");
        discoveryThread.setDaemon(true);
        discoveryThread.start();
    }

    public void stop() {
        Connection c;
        ServerSocket ss;
        DatagramSocket ds;
        Thread t;
        Thread dt;
        synchronized (lock) {
            running = false;
            ss = serverSocket;
            serverSocket = null;
            ds = discoverySocket;
            discoverySocket = null;
            c = active;
            active = null;
            t = acceptThread;
            acceptThread = null;
            dt = discoveryThread;
            discoveryThread = null;
        }
        closeQuietly(ss);
        if (t != null) t.interrupt();
        closeQuietly(ds);
        if (dt != null) dt.interrupt();
        if (c != null) {
            c.close();
            try {
                listener.onDisconnected();
            } catch (Throwable ignored) {
            }
        }
    }

    /**
     * Sends one newline-delimited JSON packet on the active TLS connection.
     * Returns true if it was written and flushed. Thread-safe.
     */
    public boolean send(String line) {
        if (line == null) return false;
        String out = line.trim();
        if (out.isEmpty() || out.indexOf('\n') >= 0 || out.indexOf('\r') >= 0) {
            Log.w(TAG, "refusing to send empty or multi-line packet");
            return false;
        }
        Connection c = active;
        if (c == null || c.closed) return false;
        return c.sendLine(out);
    }

    /** Callback for one-shot payload serving (album art). */
    public interface PayloadListener {
        /** Called synchronously after the payload socket is bound; report its port to the peer. */
        void onListening(int port);

        /** Called on the serving thread when the transfer finishes or fails. */
        void onDone(boolean ok, String detail);
    }

    /**
     * Serves one payload to the Mac over a one-shot TLS side channel (KDE payload transfer):
     * the Mac connects as TLS client and verifies our AndroidKeyStore certificate fingerprint,
     * the phone acts as TLS server and verifies the Mac client certificate against the pin.
     * Binds synchronously on the caller thread (so the port can be announced immediately),
     * then accepts and serves exactly one connection on a daemon thread. The Mac may connect
     * before accept() runs — its connection waits in the listen backlog.
     */
    public void servePayloadAsync(byte[] data, PayloadListener listener) {
        if (data == null || data.length == 0) {
            listener.onDone(false, "empty payload");
            return;
        }
        final SSLServerSocket server;
        try {
            server = bindPayloadServer();
        } catch (Throwable t) {
            Log.w(TAG, "payload bind failed: " + t);
            listener.onDone(false, "bind failed: " + t);
            return;
        }
        int port = server.getLocalPort();
        listener.onListening(port);
        Thread th = new Thread(new Runnable() {
            @Override
            public void run() {
                boolean ok = false;
                String detail = "";
                SSLSocket tls = null;
                try {
                    Socket raw = server.accept();
                    tls = (SSLSocket) raw;
                    tls.setUseClientMode(false);
                    restrictTlsProtocols(tls);
                    tls.setSoTimeout(15000);
                    tls.setTcpNoDelay(true);
                    tls.startHandshake();
                    OutputStream out = tls.getOutputStream();
                    out.write(data);
                    out.flush();
                    ok = true;
                    Log.i(TAG, "payload served " + data.length + " bytes to " + raw.getInetAddress());
                } catch (Throwable t) {
                    detail = t.toString();
                    Log.w(TAG, "payload serve failed: " + t);
                } finally {
                    closeQuietly(tls);
                    closeQuietly(server);
                }
                listener.onDone(ok, detail);
            }
        }, "btether-payload");
        th.setDaemon(true);
        th.start();
    }

    /** Current TLS peer address (Mac IP), or null when disconnected. */
    public String getPeerAddress() {
        Connection c = active;
        return c == null || c.closed ? null : c.peerAddress;
    }

    private SSLServerSocket bindPayloadServer() throws Exception {
        Identity.Credentials creds = Identity.getOrCreateCredentials(app);
        SSLContext ssl = SSLContext.getInstance("TLS");
        ssl.init(new KeyManager[]{new AliasKeyManager(creds.alias, creds.privateKey, creds.chain)},
                new TrustManager[]{new PinTrustManager(app)}, new SecureRandom());
        SSLServerSocket server = (SSLServerSocket) ssl.getServerSocketFactory().createServerSocket(0);
        server.setSoTimeout(20000);
        server.setNeedClientAuth(true);
        return server;
    }

    private static void restrictTlsProtocols(SSLSocket tls) {
        try {
            List<String> allowed = new ArrayList<>();
            for (String p : tls.getSupportedProtocols()) {
                if ("TLSv1.3".equals(p) || "TLSv1.2".equals(p)) allowed.add(p);
            }
            if (!allowed.isEmpty()) tls.setEnabledProtocols(allowed.toArray(new String[0]));
        } catch (Throwable ignored) {
        }
    }

    /**
     * Streams a file to the Mac over a one-shot TLS payload channel (phone = TLS server).
     * The file is streamed in chunks, never loaded whole into memory. The listener's
     * onListening fires synchronously after bind so the caller can announce the port.
     */
    public void servePayloadFileAsync(final File file, PayloadListener listener) {
        if (file == null || !file.isFile() || file.length() == 0) {
            listener.onDone(false, "empty or missing file");
            return;
        }
        final SSLServerSocket server;
        try {
            server = bindPayloadServer();
        } catch (Throwable t) {
            Log.w(TAG, "payload file bind failed: " + t);
            listener.onDone(false, "bind failed: " + t);
            return;
        }
        int port = server.getLocalPort();
        listener.onListening(port);
        Thread th = new Thread(new Runnable() {
            @Override
            public void run() {
                boolean ok = false;
                String detail = "";
                SSLSocket tls = null;
                FileInputStream in = null;
                try {
                    Socket raw = server.accept();
                    tls = (SSLSocket) raw;
                    tls.setUseClientMode(false);
                    restrictTlsProtocols(tls);
                    tls.setSoTimeout(20000);
                    tls.setTcpNoDelay(true);
                    tls.startHandshake();
                    in = new FileInputStream(file);
                    OutputStream out = tls.getOutputStream();
                    byte[] buf = new byte[65536];
                    long remaining = file.length();
                    int n;
                    while ((n = in.read(buf)) > 0) {
                        out.write(buf, 0, n);
                        remaining -= n;
                        if (remaining < 0) break;
                    }
                    out.flush();
                    ok = remaining == 0;
                    if (!ok) detail = "file changed during send";
                    Log.i(TAG, "payload file served " + file.getName() + " bytes=" + file.length()
                            + " ok=" + ok);
                } catch (Throwable t) {
                    detail = t.toString();
                    Log.w(TAG, "payload file serve failed: " + t);
                } finally {
                    closeQuietly(in);
                    closeQuietly(tls);
                    closeQuietly(server);
                }
                listener.onDone(ok, detail);
            }
        }, "btether-payload-file");
        th.setDaemon(true);
        th.start();
    }

    /** Callback for payload fetches (Mac -> phone file sharing). */
    public interface FetchListener {
        void onDone(boolean ok, String detail);
    }

    /**
     * Fetches exactly `size` bytes from the Mac's payload listener (Mac = TLS server,
     * phone = TLS client presenting/verifying the pinned certificates), streaming to dest.
     */
    public void fetchPayloadAsync(final String hostIp, final int port, final long size,
                                  final File dest, final FetchListener listener) {
        Thread th = new Thread(new Runnable() {
            @Override
            public void run() {
                boolean ok = false;
                String detail = "";
                SSLSocket tls = null;
                FileOutputStream out = null;
                try {
                    Socket raw = new Socket();
                    raw.connect(new InetSocketAddress(hostIp, port), 10000);
                    raw.setTcpNoDelay(true);
                    Identity.Credentials creds = Identity.getOrCreateCredentials(app);
                    SSLContext ssl = SSLContext.getInstance("TLS");
                    ssl.init(new KeyManager[]{new AliasKeyManager(creds.alias, creds.privateKey, creds.chain)},
                            new TrustManager[]{new PinTrustManager(app)}, new SecureRandom());
                    tls = (SSLSocket) ssl.getSocketFactory().createSocket(raw, hostIp, port, true);
                    tls.setUseClientMode(true);
                    restrictTlsProtocols(tls);
                    tls.setSoTimeout(20000);
                    tls.startHandshake();
                    File parent = dest.getParentFile();
                    if (parent != null) parent.mkdirs();
                    out = new FileOutputStream(dest);
                    InputStream in = tls.getInputStream();
                    byte[] buf = new byte[65536];
                    long received = 0;
                    while (received < size) {
                        int want = (int) Math.min(buf.length, size - received);
                        int n = in.read(buf, 0, want);
                        if (n < 0) break;
                        out.write(buf, 0, n);
                        received += n;
                    }
                    out.flush();
                    ok = received == size;
                    if (!ok) detail = "received " + received + " of " + size + " bytes";
                    Log.i(TAG, "payload fetched " + dest.getName() + " bytes=" + received + " ok=" + ok);
                } catch (Throwable t) {
                    detail = t.toString();
                    Log.w(TAG, "payload fetch failed: " + t);
                } finally {
                    closeQuietly(out);
                    closeQuietly(tls);
                }
                if (!ok) dest.delete();
                listener.onDone(ok, detail);
            }
        }, "btether-fetch");
        th.setDaemon(true);
        th.start();
    }

    private void acceptLoop() {
        ServerSocket ss = null;
        try {
            ss = new ServerSocket();
            ss.setReuseAddress(true);
            ss.bind(new InetSocketAddress(PORT), 8);
        } catch (Throwable t) {
            boolean expected;
            synchronized (lock) {
                expected = !running;
                if (serverSocket == ss) serverSocket = null;
                if (expected) running = false;
            }
            closeQuietly(ss);
            if (!expected) {
                Log.e(TAG, "cannot listen on port " + PORT, t);
                listener.onListenError("cannot listen on port " + PORT + ": " + t);
            }
            return;
        }

        synchronized (lock) {
            if (!running) {
                closeQuietly(ss);
                return;
            }
            serverSocket = ss;
        }
        Log.i(TAG, "listening on 0.0.0.0:" + PORT);
        listener.onListening(PORT);

        while (true) {
            synchronized (lock) {
                if (!running) break;
            }
            final Socket accepted;
            try {
                accepted = ss.accept();
            } catch (Throwable t) {
                synchronized (lock) {
                    if (!running) break;
                }
                Log.w(TAG, "accept failed: " + t);
                if (ss.isClosed()) break;
                try {
                    Thread.sleep(200L);
                } catch (InterruptedException ie) {
                    Thread.currentThread().interrupt();
                    break;
                }
                continue;
            }
            Thread connThread = new Thread(() -> handleConnection(accepted), "btether-conn");
            connThread.setDaemon(true);
            connThread.start();
        }
        closeQuietly(ss);
    }

    /**
     * KDE Connect LAN discovery: while disconnected, advertise our kdeconnect.identity over UDP
     * 1716 (limited broadcast + each IPv4 interface broadcast) every 4 seconds. The Mac daemon
     * learns the phone's current IP from the UDP source address and dials us back, so DHCP/Wi-Fi
     * changes do not require editing peer_ip in ~/.config/btether/config.
     */
    private void discoveryLoop() {
        DatagramSocket ds = null;
        try {
            ds = new DatagramSocket(null);
            ds.setReuseAddress(true);
            ds.setBroadcast(true);
            ds.bind(new InetSocketAddress(PORT));
        } catch (Throwable t) {
            closeQuietly(ds);
            try {
                ds = new DatagramSocket();
                ds.setBroadcast(true);
            } catch (Throwable t2) {
                Log.w(TAG, "UDP discovery unavailable: " + t2);
                return;
            }
        }
        synchronized (lock) {
            if (!running) {
                closeQuietly(ds);
                return;
            }
            discoverySocket = ds;
        }
        Log.i(TAG, "UDP discovery advertising from port " + ds.getLocalPort());
        while (true) {
            synchronized (lock) {
                if (!running) break;
            }
            if (!isConnected()) {
                try {
                    byte[] payload = buildIdentityJson().getBytes(StandardCharsets.UTF_8);
                    for (InetAddress target : discoveryTargets()) {
                        try {
                            ds.send(new DatagramPacket(payload, payload.length, target, PORT));
                        } catch (Throwable t) {
                            Log.d(TAG, "discovery send to " + target + " failed: " + t);
                        }
                    }
                } catch (Throwable t) {
                    Log.w(TAG, "discovery broadcast failed: " + t);
                }
            }
            try {
                Thread.sleep(4000L);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                break;
            }
        }
        closeQuietly(ds);
        synchronized (lock) {
            if (discoverySocket == ds) discoverySocket = null;
        }
    }

    /**
     * Discovery destinations: subnet/limited broadcasts plus a unicast to the Mac's
     * last-known IP (stored on every successful connection). Unicast matters because some
     * APs relay unicast between bands/clients but drop broadcast relay (e.g. phone on 5 GHz,
     * Mac on 2.4 GHz) — discovery must not depend on broadcast relay alone.
     */
    /** RFC1918 only: a tailnet/CGNAT 100.x peer address must never overwrite the LAN
     *  discovery unicast target (it is unroutable via Wi-Fi and breaks discovery). */
    private static boolean isPrivateLanIp(String ip) {
        return ip.startsWith("192.168.") || ip.startsWith("10.")
                || ip.startsWith("172.16.") || ip.startsWith("172.17.") || ip.startsWith("172.18.")
                || ip.startsWith("172.19.") || ip.startsWith("172.2") || ip.startsWith("172.30.")
                || ip.startsWith("172.31.");
    }

    private List<InetAddress> discoveryTargets() {
        Set<InetAddress> out = new LinkedHashSet<>(broadcastTargets());
        try {
            String macIp = Identity.prefs(app).getString(Identity.KEY_MAC_IP, "");
            if (macIp != null && !macIp.trim().isEmpty() && isPrivateLanIp(macIp.trim())) {
                out.add(InetAddress.getByName(macIp.trim()));
            }
        } catch (Throwable ignored) {
        }
        return new ArrayList<>(out);
    }

    private static List<InetAddress> broadcastTargets() {
        Set<InetAddress> out = new LinkedHashSet<>();
        try {
            out.add(InetAddress.getByName("255.255.255.255"));
        } catch (Throwable ignored) {
        }
        try {
            Enumeration<NetworkInterface> ifs = NetworkInterface.getNetworkInterfaces();
            while (ifs != null && ifs.hasMoreElements()) {
                NetworkInterface ni = ifs.nextElement();
                if (ni == null || !ni.isUp() || ni.isLoopback()) continue;
                for (InterfaceAddress ia : ni.getInterfaceAddresses()) {
                    InetAddress b = ia == null ? null : ia.getBroadcast();
                    if (b instanceof Inet4Address) out.add(b);
                }
                if (out.size() >= 8) break;
            }
        } catch (Throwable ignored) {
        }
        return new ArrayList<>(out);
    }

    private void handleConnection(Socket raw) {
        Connection conn = null;
        try {
            raw.setTcpNoDelay(true);
            raw.setSoTimeout(HANDSHAKE_TIMEOUT_MS);
            String peerAddr = raw.getInetAddress() != null ? raw.getInetAddress().getHostAddress() : "unknown";

            // 1. Mac identity is sent as a plaintext line before TLS starts.
            String macIdentity = readPlaintextLine(raw.getInputStream(), MAX_PLAINTEXT_LINE);
            if (macIdentity == null) throw new IOException("peer closed before sending its identity");
            macIdentity = macIdentity.trim();
            if (!macIdentity.startsWith("{") || !macIdentity.contains("kdeconnect.identity")) {
                throw new IOException("expected plaintext kdeconnect.identity line first, got: " + abbreviate(macIdentity));
            }
            Log.i(TAG, "peer " + peerAddr + " identity (plaintext): " + abbreviate(macIdentity));

            // 2. Wrap as TLS *client* over the accepted socket (Mac is the TLS server).
            Identity.Credentials creds = Identity.getOrCreateCredentials(this.app);
            PinTrustManager trust = new PinTrustManager(app);
            SSLContext ssl = SSLContext.getInstance("TLS");
            ssl.init(new KeyManager[]{new AliasKeyManager(creds.alias, creds.privateKey, creds.chain)},
                    new TrustManager[]{trust}, new SecureRandom());

            SSLSocket tls = (SSLSocket) ssl.getSocketFactory().createSocket(raw, peerAddr, PORT, true);
            tls.setUseClientMode(true);
            try {
                List<String> allowed = new ArrayList<>();
                for (String p : tls.getSupportedProtocols()) {
                    if ("TLSv1.3".equals(p) || "TLSv1.2".equals(p)) allowed.add(p);
                }
                if (!allowed.isEmpty()) tls.setEnabledProtocols(allowed.toArray(new String[0]));
            } catch (Throwable t) {
                Log.w(TAG, "could not restrict TLS protocols: " + t);
            }
            tls.setSoTimeout(HANDSHAKE_TIMEOUT_MS);
            tls.startHandshake();
            // AutoClose=true on the SSLSocket; closing raw in finally also closes the TLS socket.

            String peerFp = trust.getLastFingerprint();
            String configuredPin = Identity.prefs(app).getString(Identity.KEY_MAC_FP, "");
            SharedPreferences.Editor pe = Identity.prefs(app).edit();
            pe.putString(Identity.KEY_LAST_MAC_FP, peerFp);
            if (configuredPin == null || configuredPin.trim().isEmpty()) {
                // Trust-on-first-use: remember the first Mac we complete TLS with so a later
                // impostor with a different certificate is rejected until the user clears the pin.
                pe.putString(Identity.KEY_MAC_FP, peerFp);
                Log.i(TAG, "first connection: pinned Mac fingerprint " + peerFp);
                AppState.lastError = "";
            }
            pe.apply();

            tls.setSoTimeout(0);
            conn = new Connection(tls, peerAddr, peerFp);
            Connection old;
            synchronized (lock) {
                if (!running) return; // finally closes conn
                old = active;
                active = conn;
            }
            if (old != null) old.close();
            Log.i(TAG, "TLS handshake complete with " + peerAddr + " mac_fp=" + peerFp);
            if (peerAddr != null && isPrivateLanIp(peerAddr)) {
                Identity.prefs(app).edit().putString(Identity.KEY_MAC_IP, peerAddr).apply();
            }

            // 3. Phone identity over TLS.
            if (!conn.sendLine(buildIdentityJson())) throw new IOException("failed to send phone identity");
            // 3b. Proactive KDE pairing request. btether's own Mac ignores pair
            // packets, but KDE Connect / Tether only enables plugins (clipboard,
            // notifications, ...) after a kdeconnect.pair exchange completes.
            // First contact shows a pairing prompt in the KDE app's UI; already
            // paired deviceIds are accepted automatically by the peer.
            if (!conn.sendLine(buildPairJson())) throw new IOException("failed to send pair request");
            listener.onConnected(peerAddr, peerFp);

            // 4. Reader loop.
            BufferedReader reader = new BufferedReader(
                    new InputStreamReader(tls.getInputStream(), StandardCharsets.UTF_8));
            String line;
            while (!conn.closed) {
                synchronized (lock) {
                    if (!running) break;
                }
                line = reader.readLine();
                if (line == null) break;
                line = line.trim();
                if (line.isEmpty()) continue;
                try {
                    listener.onPacket(line);
                } catch (Throwable t) {
                    Log.e(TAG, "packet handler failed", t);
                }
            }
        } catch (Throwable t) {
            boolean wasRunning;
            synchronized (lock) {
                wasRunning = running;
            }
            if (wasRunning) Log.w(TAG, "connection ended: " + t);
        } finally {
            if (conn != null) {
                boolean wasActive;
                synchronized (lock) {
                    wasActive = (active == conn);
                    if (wasActive) active = null;
                }
                conn.close();
                if (wasActive) {
                    try {
                        listener.onDisconnected();
                    } catch (Throwable ignored) {
                    }
                }
            } else {
                closeQuietly(raw);
            }
        }
    }

    private String buildIdentityJson() throws Exception {
        String deviceId = Identity.getDeviceId(app);
        JSONObject body = new JSONObject();
        body.put("deviceId", deviceId);
        body.put("deviceName", DEVICE_NAME);
        body.put("deviceType", "phone");
        body.put("protocolVersion", 8);
        body.put("incomingCapabilities", new JSONArray(Arrays.asList(INCOMING_CAPABILITIES)));
        body.put("outgoingCapabilities", new JSONArray(Arrays.asList(OUTGOING_CAPABILITIES)));

        JSONObject packet = new JSONObject();
        packet.put("id", deviceId);
        packet.put("type", "kdeconnect.identity");
        packet.put("body", body);
        return packet.toString();
    }

    private String buildPairJson() throws Exception {
        String deviceId = Identity.getDeviceId(app);
        JSONObject body = new JSONObject();
        body.put("pair", true);
        body.put("deviceId", deviceId);
        body.put("deviceName", DEVICE_NAME);
        body.put("deviceType", "phone");
        body.put("protocolVersion", 8);
        body.put("incomingCapabilities", new JSONArray(Arrays.asList(INCOMING_CAPABILITIES)));
        body.put("outgoingCapabilities", new JSONArray(Arrays.asList(OUTGOING_CAPABILITIES)));

        JSONObject packet = new JSONObject();
        packet.put("id", deviceId);
        packet.put("type", "kdeconnect.pair");
        packet.put("body", body);
        return packet.toString();
    }

    /**
     * Reads one line from the raw socket InputStream one byte at a time, stopping at '\n'
     * without buffering ahead, so no TLS handshake bytes are consumed/lost.
     */
    private static String readPlaintextLine(InputStream in, int max) throws IOException {
        ByteArrayOutputStream buf = new ByteArrayOutputStream(128);
        while (true) {
            int b = in.read();
            if (b == -1) {
                if (buf.size() == 0) return null;
                throw new IOException("EOF before newline");
            }
            if (b == '\n') break;
            if (b == '\r') continue;
            if (buf.size() >= max) throw new IOException("pre-TLS line too long");
            buf.write(b);
        }
        return new String(buf.toByteArray(), StandardCharsets.UTF_8);
    }

    private static String abbreviate(String s) {
        if (s == null) return "null";
        return s.length() <= 300 ? s : s.substring(0, 300) + "...";
    }

    private static void closeQuietly(ServerSocket ss) {
        if (ss == null) return;
        try {
            ss.close();
        } catch (Throwable ignored) {
        }
    }

    private static void closeQuietly(Socket s) {
        if (s == null) return;
        try {
            s.close();
        } catch (Throwable ignored) {
        }
    }

    private static void closeQuietly(DatagramSocket s) {
        if (s == null) return;
        try {
            s.close();
        } catch (Throwable ignored) {
        }
    }

    private static void closeQuietly(InputStream in) {
        if (in == null) return;
        try {
            in.close();
        } catch (Throwable ignored) {
        }
    }

    private static void closeQuietly(OutputStream out) {
        if (out == null) return;
        try {
            out.close();
        } catch (Throwable ignored) {
        }
    }

    /** One TLS connection. Sends are serialized; closing is idempotent. */
    private static final class Connection {
        final SSLSocket socket;
        final String peerAddress;
        final String peerFingerprint;
        final Object writeLock = new Object();
        volatile boolean closed;

        Connection(SSLSocket socket, String peerAddress, String peerFingerprint) {
            this.socket = socket;
            this.peerAddress = peerAddress;
            this.peerFingerprint = peerFingerprint;
        }

        boolean sendLine(String line) {
            synchronized (writeLock) {
                if (closed) return false;
                try {
                    OutputStream out = socket.getOutputStream();
                    out.write((line + "\n").getBytes(StandardCharsets.UTF_8));
                    out.flush();
                    return true;
                } catch (Throwable t) {
                    Log.w(TAG, "TLS send failed: " + t);
                    closed = true;
                    closeQuietly(socket);
                    return false;
                }
            }
        }

        void close() {
            closed = true;
            synchronized (writeLock) {
                closeQuietly(socket);
            }
        }
    }

    /** X509KeyManager that always presents our single AndroidKeyStore identity. */
    private static final class AliasKeyManager implements X509KeyManager {
        private final String alias;
        private final PrivateKey key;
        private final X509Certificate[] chain;

        AliasKeyManager(String alias, PrivateKey key, X509Certificate[] chain) {
            this.alias = alias;
            this.key = key;
            this.chain = chain;
        }

        @Override
        public String[] getClientAliases(String keyType, Principal[] issuers) {
            return new String[]{alias};
        }

        @Override
        public String chooseClientAlias(String[] keyType, Principal[] issuers, Socket socket) {
            return alias;
        }

        @Override
        public String[] getServerAliases(String keyType, Principal[] issuers) {
            return new String[]{alias};
        }

        @Override
        public String chooseServerAlias(String keyType, Principal[] issuers, Socket socket) {
            return alias;
        }

        @Override
        public X509Certificate[] getCertificateChain(String alias) {
            return this.alias.equals(alias) ? chain.clone() : null;
        }

        @Override
        public PrivateKey getPrivateKey(String alias) {
            return this.alias.equals(alias) ? key : null;
        }
    }

    /**
     * v0 trust policy: accept any Mac certificate, record its SHA-256 fingerprint, and enforce
     * pinning when prefs "mac_fp" is set. (Manual peer_fp on the Mac side is the primary check.)
     */
    private static final class PinTrustManager implements X509TrustManager {
        private final Context app;
        private volatile String lastFingerprint = "";

        PinTrustManager(Context app) {
            this.app = app.getApplicationContext();
        }

        String getLastFingerprint() {
            return lastFingerprint;
        }

        @Override
        public void checkClientTrusted(X509Certificate[] chain, String authType) throws CertificateException {
            // Used when the phone is the TLS server (one-shot payload channel): the Mac
            // presents its certificate as a client; enforce the same pin as the main channel.
            verifyPeer(chain);
        }

        @Override
        public void checkServerTrusted(X509Certificate[] chain, String authType) throws CertificateException {
            verifyPeer(chain);
        }

        private void verifyPeer(X509Certificate[] chain) throws CertificateException {
            if (chain == null || chain.length == 0 || chain[0] == null) {
                throw new CertificateException("empty server certificate chain");
            }
            String fp;
            try {
                fp = Identity.sha256Hex(chain[0].getEncoded());
            } catch (Exception e) {
                throw new CertificateException("cannot hash peer certificate: " + e);
            }
            lastFingerprint = fp;
            String pin = Identity.prefs(app).getString(Identity.KEY_MAC_FP, "");
            if (pin != null && !pin.trim().isEmpty()) {
                String want = Identity.normalizePin(pin);
                String got = Identity.normalizePin(fp);
                if (!want.equals(got)) {
                    throw new CertificateException("pinned Mac fingerprint mismatch: expected " + want + " got " + got);
                }
            }
        }

        @Override
        public X509Certificate[] getAcceptedIssuers() {
            return new X509Certificate[0];
        }
    }
}
