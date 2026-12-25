package com.vedantdadhich.btether;

import android.content.Context;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Log;

import java.security.KeyPairGenerator;
import java.security.KeyStore;
import java.security.MessageDigest;
import java.security.PrivateKey;
import java.security.SecureRandom;
import java.security.cert.Certificate;
import java.security.cert.X509Certificate;
import java.security.spec.ECGenParameterSpec;
import java.util.Locale;

/**
 * Persistent phone identity: 32 lowercase hex deviceId (SharedPreferences) and a
 * self-signed EC P-256 certificate/key living in AndroidKeyStore under alias
 * "btether-<deviceId>". No BouncyCastle and no XML resources are needed.
 */
public final class Identity {
    private static final String TAG = "btether-identity";
    public static final String PREFS = "btether";
    public static final String KEY_DEVICE_ID = "device_id";
    public static final String KEY_MAC_FP = "mac_fp";
    public static final String KEY_LAST_MAC_FP = "last_mac_fp";
    public static final String KEY_MAC_IP = "mac_ip";
    public static final String KEY_START_ON_BOOT = "start_on_boot";

    private static final String KEYSTORE = "AndroidKeyStore";
    private static final char[] HEX = "0123456789abcdef".toCharArray();

    private Identity() {}

    public static SharedPreferences prefs(Context ctx) {
        return ctx.getApplicationContext().getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    /** 32 lowercase hex chars, generated once and persisted. */
    public static synchronized String getDeviceId(Context ctx) {
        SharedPreferences p = prefs(ctx);
        String id = p.getString(KEY_DEVICE_ID, null);
        if (isValidDeviceId(id)) return id;
        byte[] rnd = new byte[16];
        new SecureRandom().nextBytes(rnd);
        StringBuilder sb = new StringBuilder(32);
        for (byte b : rnd) {
            sb.append(HEX[(b >> 4) & 0xf]).append(HEX[b & 0xf]);
        }
        id = sb.toString();
        p.edit().putString(KEY_DEVICE_ID, id).commit();
        Log.i(TAG, "generated deviceId " + id);
        return id;
    }

    private static boolean isValidDeviceId(String id) {
        if (id == null || id.length() != 32) return false;
        for (int i = 0; i < id.length(); i++) {
            char c = id.charAt(i);
            boolean ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
            if (!ok) return false;
        }
        return true;
    }

    public static String getAlias(Context ctx) {
        return "btether-" + getDeviceId(ctx);
    }

    public static final class Credentials {
        public final String alias;
        public final PrivateKey privateKey;
        public final X509Certificate certificate;
        public final X509Certificate[] chain;

        Credentials(String alias, PrivateKey privateKey, X509Certificate certificate, X509Certificate[] chain) {
            this.alias = alias;
            this.privateKey = privateKey;
            this.certificate = certificate;
            this.chain = chain;
        }
    }

    /**
     * Loads (or creates) the AndroidKeyStore EC P-256 identity. The KeyPairGenerator in
     * AndroidKeyStore also generates a self-signed X.509 certificate whose subject CN is the alias.
     */
    public static synchronized Credentials getOrCreateCredentials(Context ctx) throws Exception {
        Context app = ctx.getApplicationContext();
        String alias = getAlias(app);
        KeyStore ks = KeyStore.getInstance(KEYSTORE);
        ks.load(null);

        if (!ks.containsAlias(alias)) {
            Log.i(TAG, "generating AndroidKeyStore EC P-256 identity alias=" + alias);
            KeyPairGenerator kpg = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, KEYSTORE);
            KeyGenParameterSpec spec = new KeyGenParameterSpec.Builder(
                    alias, KeyProperties.PURPOSE_SIGN | KeyProperties.PURPOSE_VERIFY)
                    .setAlgorithmParameterSpec(new ECGenParameterSpec("secp256r1"))
                    // Conscrypt's TLS 1.2 ECDSA path signs a precomputed digest with
                    // NONEwithECDSA, which AndroidKeyStore authorizes as DIGEST_NONE. The
                    // SHA-* entries keep SHA256withECDSA (X.509/self-signed cert) usable.
                    .setDigests(KeyProperties.DIGEST_NONE, KeyProperties.DIGEST_SHA256,
                            KeyProperties.DIGEST_SHA384, KeyProperties.DIGEST_SHA512)
                    .setUserAuthenticationRequired(false)
                    .build();
            kpg.initialize(spec);
            kpg.generateKeyPair();
        }

        PrivateKey key = null;
        Certificate certObj = null;
        KeyStore.Entry entry = ks.getEntry(alias, null);
        if (entry instanceof KeyStore.PrivateKeyEntry) {
            KeyStore.PrivateKeyEntry pke = (KeyStore.PrivateKeyEntry) entry;
            key = pke.getPrivateKey();
            Certificate[] chain = pke.getCertificateChain();
            if (chain != null && chain.length > 0) certObj = chain[0];
        }
        if (key == null) key = (PrivateKey) ks.getKey(alias, null);
        if (certObj == null) certObj = ks.getCertificate(alias);
        if (key == null) throw new IllegalStateException("AndroidKeyStore returned no private key for " + alias);
        if (!(certObj instanceof X509Certificate)) {
            throw new IllegalStateException("AndroidKeyStore returned no X.509 certificate for " + alias);
        }
        X509Certificate cert = (X509Certificate) certObj;
        return new Credentials(alias, key, cert, new X509Certificate[]{cert});
    }

    public static X509Certificate getOrCreateCertificate(Context ctx) throws Exception {
        return getOrCreateCredentials(ctx).certificate;
    }

    public static String sha256Fingerprint(X509Certificate cert) throws Exception {
        return sha256Hex(cert.getEncoded());
    }

    /** Colon-separated lowercase hex SHA-256, e.g. "ab:cd:...". */
    public static String sha256Hex(byte[] data) throws Exception {
        MessageDigest md = MessageDigest.getInstance("SHA-256");
        byte[] d = md.digest(data);
        StringBuilder sb = new StringBuilder(d.length * 3);
        for (int i = 0; i < d.length; i++) {
            if (i > 0) sb.append(':');
            sb.append(HEX[(d[i] >> 4) & 0xf]).append(HEX[d[i] & 0xf]);
        }
        return sb.toString();
    }

    /** Normalizes a fingerprint pin for comparison: lowercase hex only, optional "sha256:" and separators stripped. */
    public static String normalizePin(String pin) {
        if (pin == null) return "";
        String s = pin.trim().toLowerCase(Locale.US);
        if (s.startsWith("sha256:")) s = s.substring(7);
        StringBuilder sb = new StringBuilder(s.length());
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (c == ':' || c == ' ' || c == '-' || c == '\t' || c == '\n' || c == '\r') continue;
            sb.append(c);
        }
        return sb.toString();
    }
}
