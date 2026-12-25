package com.vedantdadhich.btether;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ServiceInfo;
import android.graphics.drawable.Icon;
import android.media.AudioAttributes;
import android.media.MediaPlayer;
import android.media.Ringtone;
import android.media.RingtoneManager;
import android.net.Uri;
import android.net.wifi.WifiManager;
import android.os.BatteryManager;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.PersistableBundle;
import android.os.PowerManager;
import android.os.SystemClock;
import android.util.Log;
import android.widget.Toast;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.File;
import java.util.ArrayDeque;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.TimeUnit;

/**
 * Foreground service that owns the Blood core handle, the TLS transport, the battery receiver,
 * the find-phone ringer, and executes actions returned by the core.
 *
 * Threads:
 *   - main thread: Android framework calls (clipboard, media, notifications, ringtones)
 *   - btether-core: creates the native handle, then exits
 *   - btether-events: serial queue for events posted by NLS/media/clipboard/battery code
 *   - btether-accept / btether-conn: Transport socket threads
 */
public class BtetherService extends Service implements Transport.Listener, BloodCore.Sink {
    public static final String TAG = "btether";
    public static final String DEVICE_NAME = "CMF btether";
    public static final int NOTIFICATION_ID = 1716;
    public static final String CHANNEL_ID = "btether_service";
    public static final String ACTION_STOP = "com.vedantdadhich.btether.action.STOP";
    public static final String ACTION_STOP_RING = "com.vedantdadhich.btether.action.STOP_RING";

    private static final long RING_TIMEOUT_MS = 60000L;

    private static volatile BtetherService sInstance;

    // Blood core state is owned exclusively by this single-thread executor.
    // std.hot boxes in the core are thread-affine (created, used and destroyed on the
    // same thread), so every native call runs on "btether-core" in FIFO order.
    private ExecutorService coreExecutor;
    private long coreHandle;
    private volatile boolean coreReady;
    private volatile boolean coreUnavailable;
    private volatile boolean destroyed;

    private Transport transport;
    private Handler mainHandler;
    private RingPlayer ring;
    private PowerManager.WakeLock wakeLock;
    private WifiManager.WifiLock wifiLock;

    // Battery snapshot, written on main thread, read anywhere.
    private volatile boolean hasBattery;
    private volatile int lastCharge;
    private volatile boolean lastCharging;

    // Clipboard dedupe for text we placed from the Mac.
    private static volatile String sLastRemoteClip;
    private static volatile long sLastRemoteClipAt;

    // Service-level clipboard listener. Android only dispatches clip-changed callbacks to apps
    // that are focused or are the selected default IME, so in the background this fires when
    // the user has picked the btether keyboard — giving automatic phone->Mac sync with no taps.
    private ClipboardManager clipboardManager;
    private final ClipboardManager.OnPrimaryClipChangedListener clipListener =
            new ClipboardManager.OnPrimaryClipChangedListener() {
                @Override
                public void onPrimaryClipChanged() {
                    String text = ClipboardReadActivity.readClipText(BtetherService.this);
                    if (text == null || text.isEmpty()) return;
                    if (shouldIgnoreLocalClip(text)) return;
                    if (text.length() > 262144) text = text.substring(0, 262144);
                    try {
                        JSONObject ev = new JSONObject();
                        ev.put("type", "clipboard");
                        ev.put("text", text);
                        submitEvent(ev.toString());
                    } catch (JSONException e) {
                        Log.w(TAG, "clipboard event: " + e);
                    }
                }
            };

    // ------------------------------------------------------------------ lifecycle

    @Override
    public void onCreate() {
        super.onCreate();
        sInstance = this;
        mainHandler = new Handler(Looper.getMainLooper());
        AppState.resetForServiceStart();

        coreExecutor = Executors.newSingleThreadExecutor(r -> {
            Thread t = new Thread(r, "btether-core");
            t.setDaemon(true);
            return t;
        });
        startCore();

        createChannel();
        registerBatteryReceiver();
        registerClipboardListener();
        acquireKeepAliveLocks();

        transport = new Transport(this, this);
        transport.start();
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        String action = intent != null ? intent.getAction() : null;
        if (ACTION_STOP.equals(action)) {
            stopSelf();
            return START_NOT_STICKY;
        }
        if (ACTION_STOP_RING.equals(action)) {
            stopRing();
            return START_STICKY;
        }
        startInForeground();
        return START_STICKY;
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    @Override
    public void onDestroy() {
        destroyed = true;
        if (sInstance == this) sInstance = null;

        if (mainHandler != null) mainHandler.removeCallbacksAndMessages(null);
        stopRing();

        try {
            if (transport != null) transport.stop();
        } catch (Throwable t) {
            Log.w(TAG, "transport stop: " + t);
        }
        try {
            if (batteryReceiver != null) unregisterReceiver(batteryReceiver);
        } catch (Throwable ignored) {
        }
        unregisterClipboardListener();
        releaseKeepAliveLocks();

        final ExecutorService ex = coreExecutor;
        coreExecutor = null;
        if (ex != null) {
            try {
                Future<?> cleanup = ex.submit(() -> {
                    if (coreReady) {
                        long h = coreHandle;
                        coreHandle = 0L;
                        coreReady = false;
                        BloodCore.destroy(h);
                    }
                });
                ex.shutdown();
                cleanup.get(1500L, TimeUnit.MILLISECONDS);
            } catch (Throwable t) {
                Log.w(TAG, "core cleanup: " + t);
            }
            ex.shutdownNow();
        }

        AppState.resetStopped();
        super.onDestroy();
    }

    private void startInForeground() {
        Notification n = buildNotification();
        try {
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(NOTIFICATION_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
            } else {
                startForeground(NOTIFICATION_ID, n);
            }
        } catch (Throwable t) {
            Log.e(TAG, "startForeground failed", t);
            AppState.lastError = "startForeground failed: " + t;
            stopSelf();
        }
    }

    // ------------------------------------------------------------------ core (single thread)

    private void startCore() {
        final ExecutorService ex = coreExecutor;
        if (ex == null) return;
        try {
            ex.execute(() -> {
                AppState.coreVersion = BloodCore.version();
                try {
                    long h = BloodCore.create(getFilesDir());
                    if (destroyed) {
                        BloodCore.destroy(h);
                        return;
                    }
                    coreHandle = h;
                    coreReady = true;
                    AppState.coreState = "ready";
                    // Tell the core which identity the Java layer advertises in kdeconnect.identity.
                    try {
                        JSONObject hello = new JSONObject();
                        hello.put("type", "hello");
                        hello.put("deviceId", Identity.getDeviceId(this));
                        hello.put("deviceName", DEVICE_NAME);
                        hello.put("deviceType", "phone");
                        hello.put("protocolVersion", 8);
                        processEvent(hello.toString());
                    } catch (JSONException e) {
                        Log.w(TAG, "hello event: " + e);
                    }
                    Log.i(TAG, "Blood core ready (nativeVersion=" + AppState.coreVersion + ")");
                    updateNotification();
                } catch (Throwable err) {
                    coreUnavailable = true;
                    AppState.coreState = "unavailable (" + shortMessage(err) + ")";
                    Log.w(TAG, "Blood core unavailable: " + err);
                    updateNotification();
                }
            });
        } catch (RejectedExecutionException e) {
            coreUnavailable = true;
            AppState.coreState = "unavailable (executor rejected start)";
        }
    }

    /** Called on Transport reader thread for each packet line from the Mac. */
    @Override
    public void onPacket(final String line) {
        if (line == null || line.isEmpty()) return;
        final ExecutorService ex = coreExecutor;
        if (ex == null || destroyed) return;
        try {
            ex.execute(() -> {
                if (destroyed || coreUnavailable || !coreReady) return;
                BloodCore.Result r = BloodCore.onPacket(coreHandle, line);
                BloodCore.dispatch(r, this);
            });
        } catch (RejectedExecutionException e) {
            Log.d(TAG, "packet dropped (core executor shut down)");
        }
    }

    /** Static entry point for NLS/media/clipboard/battery code to feed an event to Blood. */
    public static void postEvent(JSONObject event) {
        if (event == null) return;
        BtetherService s = sInstance;
        if (s == null) {
            Log.d(TAG, "event dropped (service not running): " + event.optString("type"));
            return;
        }
        s.submitEvent(event.toString());
    }

    private void submitEvent(final String json) {
        if (json == null) return;
        final ExecutorService ex = coreExecutor;
        if (ex == null || destroyed) return;
        try {
            ex.execute(() -> processEvent(json));
        } catch (RejectedExecutionException e) {
            Log.d(TAG, "event dropped (core executor shut down)");
        }
    }

    private void processEvent(String json) {
        if (destroyed || coreUnavailable || !coreReady) return;
        BloodCore.Result r = BloodCore.onEvent(coreHandle, json);
        BloodCore.dispatch(r, this);
    }

    // ------------------------------------------------------------------ BloodCore.Sink

    @Override
    public void onSendLine(String jsonLine) {
        Transport t = transport;
        if (t == null || !t.isConnected()) {
            Log.d(TAG, "send dropped (no TLS peer): " + abbreviate(jsonLine));
            return;
        }
        if (!t.send(jsonLine)) Log.w(TAG, "TLS send failed (" + jsonLine.length() + " chars)");
    }

    @Override
    public void onAction(JSONObject action) {
        if (action == null) return;
        final JSONObject copy = action;
        Handler h = mainHandler;
        if (h == null) return;
        h.post(() -> executeAction(copy));
    }

    private void executeAction(JSONObject a) {
        String type = a.optString("type", "");
        try {
            switch (type) {
                case "clipboard_set": {
                    String text = a.optString("text", "");
                    if (!text.isEmpty()) setRemoteClipboard(text);
                    break;
                }
                case "notification_dismiss": {
                    String id = a.optString("id", a.optString("key", ""));
                    if (!id.isEmpty()) NotificationService.dismiss(id);
                    break;
                }
                case "notification_sync": {
                    // Blood answer to kdeconnect.notification.request: announce active notifications.
                    NotificationService.resendActive();
                    break;
                }
                case "toast": {
                    String text = a.optString("text", "");
                    Toast.makeText(this, text.isEmpty() ? "Ping" : text, Toast.LENGTH_SHORT).show();
                    break;
                }
                case "notification_reply": {
                    String replyId = a.optString("replyId", a.optString("id", ""));
                    String message = a.optString("message", a.optString("text", ""));
                    if (!replyId.isEmpty()) NotificationService.reply(replyId, message);
                    break;
                }
                case "media_action":
                    NotificationService.mediaAction(a.optString("action", ""));
                    break;
                case "media_state_request":
                    NotificationService.publishCurrentMedia(true);
                    break;
                case "media_art_request": {
                    String url = a.optString("url", "");
                    byte[] jpeg = NotificationService.currentArtworkJpeg();
                    Transport t = transport;
                    if (jpeg == null) {
                        Log.d(TAG, "media_art_request but no artwork available: " + url);
                        break;
                    }
                    if (t == null) {
                        Log.w(TAG, "media_art_request but transport unavailable");
                        break;
                    }
                    final int size = jpeg.length;
                    final String reqUrl = url;
                    t.servePayloadAsync(jpeg, new Transport.PayloadListener() {
                        @Override
                        public void onListening(int port) {
                            try {
                                JSONObject ev = new JSONObject();
                                ev.put("type", "media_art_offer");
                                ev.put("size", size);
                                ev.put("port", port);
                                ev.put("url", reqUrl);
                                submitEvent(ev.toString());
                                Log.i(TAG, "album art offered port=" + port + " bytes=" + size);
                            } catch (JSONException e) {
                                Log.w(TAG, "media_art_offer event: " + e);
                            }
                        }

                        @Override
                        public void onDone(boolean ok, String detail) {
                            Log.i(TAG, "album art payload done ok=" + ok + " bytes=" + size
                                    + (detail == null || detail.isEmpty() ? "" : " " + detail));
                        }
                    });
                    break;
                }
                case "ring":
                    startRing();
                    break;
                case "file_fetch": {
                    String name = a.optString("name", "ReceivedFile");
                    long size = a.optLong("size", 0L);
                    int port = a.optInt("port", 0);
                    String ip = transport == null ? null : transport.getPeerAddress();
                    if (ip == null || size <= 0 || port <= 0) {
                        Log.w(TAG, "file_fetch ignored (ip=" + ip + " size=" + size + " port=" + port + ")");
                        break;
                    }
                    File dir = getExternalFilesDir(null);
                    File baseDir = dir != null ? new File(dir, "received") : new File(getFilesDir(), "received");
                    String clean = sanitizeFileName(name);
                    if (new File(baseDir, clean).exists()) {
                        clean = System.currentTimeMillis() + "-" + clean;
                    }
                    final File dest = new File(baseDir, clean);
                    final String cleanName = clean;
                    Log.i(TAG, "receiving file " + cleanName + " (" + size + " bytes) from " + ip + ":" + port);
                    transport.fetchPayloadAsync(ip, port, size, dest, new Transport.FetchListener() {
                        @Override
                        public void onDone(boolean ok, String detail) {
                            if (ok) {
                                Log.i(TAG, "file received: " + cleanName);
                                Handler h = mainHandler;
                                if (h != null) {
                                    h.post(new Runnable() {
                                        @Override
                                        public void run() {
                                            Toast.makeText(BtetherService.this,
                                                    "Received " + cleanName, Toast.LENGTH_SHORT).show();
                                        }
                                    });
                                }
                            } else {
                                Log.w(TAG, "file fetch failed for " + cleanName + ": " + detail);
                            }
                        }
                    });
                    break;
                }
                case "stop_ring":
                    stopRing();
                    break;
                default:
                    Log.w(TAG, "unknown core action type=" + type + " " + abbreviate(a.toString()));
            }
        } catch (Throwable t) {
            Log.e(TAG, "action " + type + " failed", t);
        }
    }

    // ------------------------------------------------------------------ file sharing (phone -> Mac)

    /** One file queued by ShareActivity for sending to the Mac. */
    public static final class ShareItem {
        public final File file;
        public final String name;
        public final boolean temp;

        public ShareItem(File file, String name, boolean temp) {
            this.file = file;
            this.name = name;
            this.temp = temp;
        }
    }

    private final ArrayDeque<ShareItem> fileQueue = new ArrayDeque<>();
    private boolean fileSending;

    /** Static entry point for ShareActivity: queue files; they are sent one at a time. */
    public static void sendSharedFiles(List<ShareItem> items) {
        BtetherService s = sInstance;
        if (s == null || items == null || items.isEmpty()) {
            Log.d(TAG, "sendSharedFiles dropped (service not running)");
            return;
        }
        synchronized (s.fileQueue) {
            s.fileQueue.addAll(items);
        }
        s.startNextFile();
    }

    /** Static entry point for ShareActivity text shares. */
    public static void sendSharedText(String text) {
        if (text == null || text.isEmpty()) return;
        try {
            JSONObject ev = new JSONObject();
            ev.put("type", "share_text");
            ev.put("text", text);
            BtetherService.postEvent(ev);
        } catch (JSONException e) {
            Log.w(TAG, "share_text event: " + e);
        }
    }

    private void startNextFile() {
        final ShareItem item;
        synchronized (fileQueue) {
            if (fileSending) return;
            item = fileQueue.pollFirst();
            if (item == null) return;
            fileSending = true;
        }
        Transport t = transport;
        if (t == null) {
            synchronized (fileQueue) {
                fileSending = false;
            }
            if (item.temp) item.file.delete();
            Log.w(TAG, "file send aborted: transport unavailable");
            return;
        }
        final long size = item.file.length();
        t.servePayloadFileAsync(item.file, new Transport.PayloadListener() {
            @Override
            public void onListening(int port) {
                try {
                    JSONObject ev = new JSONObject();
                    ev.put("type", "file_offer");
                    ev.put("name", item.name);
                    ev.put("size", size);
                    ev.put("port", port);
                    ev.put("time", System.currentTimeMillis());
                    submitEvent(ev.toString());
                    Log.i(TAG, "file offered " + item.name + " port=" + port + " bytes=" + size);
                } catch (JSONException e) {
                    Log.w(TAG, "file_offer event: " + e);
                }
            }

            @Override
            public void onDone(boolean ok, String detail) {
                if (item.temp) item.file.delete();
                Log.i(TAG, "file send done ok=" + ok + " name=" + item.name
                        + (detail == null || detail.isEmpty() ? "" : " " + detail));
                synchronized (fileQueue) {
                    fileSending = false;
                }
                startNextFile();
            }
        });
    }

    static String sanitizeFileName(String raw) {
        String name = raw == null ? "" : raw;
        int slash = Math.max(name.lastIndexOf('/'), name.lastIndexOf('\\'));
        if (slash >= 0) name = name.substring(slash + 1);
        int start = 0;
        while (start < name.length() && name.charAt(start) == '.') start++;
        name = name.substring(start).trim();
        if (name.isEmpty()) name = "ReceivedFile";
        if (name.length() > 180) name = name.substring(0, 180);
        return name;
    }

    // ------------------------------------------------------------------ clipboard (Mac -> Android)

    private void setRemoteClipboard(String text) {
        ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
        if (cm == null) return;
        ClipData clip = ClipData.newPlainText("btether", text);
        try {
            PersistableBundle extras = new PersistableBundle();
            extras.putBoolean(ClipDescription.EXTRA_IS_REMOTE_DEVICE, true);
            extras.putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, false);
            clip.getDescription().setExtras(extras);
        } catch (Throwable t) {
            Log.w(TAG, "clip extras: " + t);
        }
        sLastRemoteClip = text;
        sLastRemoteClipAt = SystemClock.elapsedRealtime();
        try {
            cm.setPrimaryClip(clip);
        } catch (Throwable t) {
            Log.w(TAG, "setPrimaryClip failed: " + t);
        }
    }

    /**
     * True when a clipboard change is just the echo of text we placed from the Mac
     * (within a short window). Clipboard listeners / ClipboardReadActivity use this to avoid
     * bouncing the Mac's own clipboard back to it.
     */
    public static boolean shouldIgnoreLocalClip(String text) {
        String last = sLastRemoteClip;
        return text != null && last != null && text.equals(last)
                && (SystemClock.elapsedRealtime() - sLastRemoteClipAt) < 5000L;
    }

    // ------------------------------------------------------------------ keep-alive locks

    /**
     * Holds a partial WakeLock + low-latency Wi-Fi lock for the service lifetime. Without these,
     * aggressive OEM sleep (Wi-Fi off / process frozen with screen off) makes the phone
     * unreachable: the Mac dials forever while the kernel never delivers to the app. Released
     * in onDestroy (service stopped via notification Stop / app killed).
     */
    private void acquireKeepAliveLocks() {
        try {
            PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
            if (pm != null) {
                wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "btether:keepalive");
                wakeLock.setReferenceCounted(false);
                wakeLock.acquire();
                Log.i(TAG, "wake lock acquired");
            }
        } catch (Throwable t) {
            Log.w(TAG, "wake lock failed: " + t);
        }
        try {
            WifiManager wm = (WifiManager) getApplicationContext().getSystemService(Context.WIFI_SERVICE);
            if (wm != null) {
                wifiLock = wm.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "btether:wifi");
                wifiLock.setReferenceCounted(false);
                wifiLock.acquire();
                Log.i(TAG, "wifi lock acquired");
            }
        } catch (Throwable t) {
            Log.w(TAG, "wifi lock failed: " + t);
        }
    }

    private void releaseKeepAliveLocks() {
        try {
            if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
        } catch (Throwable ignored) {
        }
        wakeLock = null;
        try {
            if (wifiLock != null && wifiLock.isHeld()) wifiLock.release();
        } catch (Throwable ignored) {
        }
        wifiLock = null;
    }

    // ------------------------------------------------------------------ clipboard listener (service)

    private void registerClipboardListener() {
        try {
            clipboardManager = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            if (clipboardManager != null) {
                clipboardManager.addPrimaryClipChangedListener(clipListener);
                Log.i(TAG, "clipboard listener registered");
            }
        } catch (Throwable t) {
            Log.w(TAG, "clipboard listener registration failed: " + t);
        }
    }

    private void unregisterClipboardListener() {
        try {
            if (clipboardManager != null) {
                clipboardManager.removePrimaryClipChangedListener(clipListener);
            }
        } catch (Throwable ignored) {
        }
    }

    // ------------------------------------------------------------------ battery

    private BroadcastReceiver batteryReceiver;

    private void registerBatteryReceiver() {
        batteryReceiver = new BroadcastReceiver() {
            @Override
            public void onReceive(Context context, Intent intent) {
                if (intent == null) return;
                int level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1);
                int scale = intent.getIntExtra(BatteryManager.EXTRA_SCALE, -1);
                int status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1);
                int plugged = intent.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0);
                if (level < 0 || scale <= 0) return;
                int charge = Math.round(level * 100f / scale);
                boolean charging = status == BatteryManager.BATTERY_STATUS_CHARGING
                        || status == BatteryManager.BATTERY_STATUS_FULL || plugged != 0;
                if (!hasBattery || charge != lastCharge || charging != lastCharging) {
                    hasBattery = true;
                    lastCharge = charge;
                    lastCharging = charging;
                    publishBattery();
                }
            }
        };
        IntentFilter filter = new IntentFilter(Intent.ACTION_BATTERY_CHANGED);
        try {
            if (Build.VERSION.SDK_INT >= 33) {
                registerReceiver(batteryReceiver, filter, Context.RECEIVER_NOT_EXPORTED);
            } else {
                registerReceiver(batteryReceiver, filter);
            }
        } catch (Throwable t) {
            Log.w(TAG, "battery receiver registration failed: " + t);
        }
    }

    private void publishBattery() {
        if (!hasBattery) return;
        try {
            JSONObject ev = new JSONObject();
            ev.put("type", "battery");
            ev.put("charge", lastCharge);
            ev.put("charging", lastCharging);
            AppState.lastBattery = lastCharge + "%" + (lastCharging ? " charging" : "");
            submitEvent(ev.toString());
        } catch (JSONException e) {
            Log.w(TAG, "battery event: " + e);
        }
    }

    // ------------------------------------------------------------------ find phone

    private void startRing() {
        Handler h = mainHandler;
        if (h == null) return;
        h.removeCallbacks(ringTimeout);
        if (ring != null) {
            ring.stop();
            ring = null;
        }
        RingPlayer r = new RingPlayer();
        if (!r.start(this)) {
            AppState.lastError = "find-phone: no alarm/ringtone URI available";
            AppState.ringing = false;
            updateNotification();
            return;
        }
        ring = r;
        AppState.ringing = true;
        Log.i(TAG, "find-phone ring started");
        h.postDelayed(ringTimeout, RING_TIMEOUT_MS);
        updateNotification();
    }

    private void stopRing() {
        if (mainHandler != null) mainHandler.removeCallbacks(ringTimeout);
        RingPlayer r = ring;
        ring = null;
        if (r != null) {
            r.stop();
            Log.i(TAG, "find-phone ring stopped");
        }
        if (AppState.ringing) {
            AppState.ringing = false;
            updateNotification();
        }
    }

    private final Runnable ringTimeout = new Runnable() {
        @Override
        public void run() {
            Log.i(TAG, "find-phone ring timeout");
            stopRing();
        }
    };

    private static final class RingPlayer {
        private MediaPlayer player;
        private Ringtone fallback;

        boolean start(Context ctx) {
            Uri uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM);
            if (uri == null) uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE);
            if (uri == null) uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION);
            if (uri == null) return false;
            AudioAttributes attrs = new AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build();
            try {
                MediaPlayer mp = new MediaPlayer();
                mp.setAudioAttributes(attrs);
                mp.setDataSource(ctx, uri);
                mp.setLooping(true);
                mp.prepare();
                mp.start();
                player = mp;
                return true;
            } catch (Throwable t) {
                Log.w(TAG, "MediaPlayer alarm failed, trying Ringtone fallback: " + t);
            }
            try {
                Ringtone rt = RingtoneManager.getRingtone(ctx, uri);
                if (rt != null) {
                    rt.setAudioAttributes(attrs);
                    rt.play();
                    fallback = rt;
                    return true;
                }
            } catch (Throwable t) {
                Log.w(TAG, "ringtone fallback failed: " + t);
            }
            return false;
        }

        void stop() {
            if (player != null) {
                try {
                    if (player.isPlaying()) player.stop();
                } catch (Throwable ignored) {
                }
                try {
                    player.release();
                } catch (Throwable ignored) {
                }
                player = null;
            }
            if (fallback != null) {
                try {
                    fallback.stop();
                } catch (Throwable ignored) {
                }
                fallback = null;
            }
        }
    }

    // ------------------------------------------------------------------ Transport.Listener

    @Override
    public void onListening(int port) {
        AppState.listening = true;
        AppState.port = port;
        AppState.listenError = "";
        updateNotification();
    }

    @Override
    public void onListenError(String message) {
        AppState.listening = false;
        AppState.listenError = message == null ? "" : message;
        AppState.lastError = AppState.listenError;
        updateNotification();
    }

    @Override
    public void onConnected(String peerAddress, String peerFingerprint) {
        AppState.peerConnected = true;
        AppState.peerAddress = peerAddress == null ? "" : peerAddress;
        AppState.peerFingerprint = peerFingerprint == null ? "" : peerFingerprint;
        updateNotification();

        // Tell the core first: a new connection clears its last-sent dedupe state so the
        // battery/media snapshots below are actually emitted on the wire.
        try {
            JSONObject ev = new JSONObject();
            ev.put("type", "transport");
            ev.put("state", "connected");
            ev.put("peer", AppState.peerAddress);
            submitEvent(ev.toString());
        } catch (JSONException e) {
            Log.w(TAG, "transport event: " + e);
        }

        // Send current battery + media; active notifications follow when the Mac sends
        // kdeconnect.notification.request (its connect burst), avoiding double announcements.
        publishBattery();
        NotificationService.publishCurrentMedia(true);
        Log.i(TAG, "Mac connected: " + AppState.peerAddress + " mac_fp=" + AppState.peerFingerprint);
    }

    @Override
    public void onDisconnected() {
        boolean wasConnected = AppState.peerConnected;
        AppState.peerConnected = false;
        updateNotification();
        if (wasConnected) {
            try {
                JSONObject ev = new JSONObject();
                ev.put("type", "transport");
                ev.put("state", "disconnected");
                submitEvent(ev.toString());
            } catch (JSONException e) {
                Log.w(TAG, "transport event: " + e);
            }
        }
    }

    // ------------------------------------------------------------------ notification

    private void createChannel() {
        NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
        if (nm == null) return;
        NotificationChannel ch = new NotificationChannel(CHANNEL_ID, "btether service", NotificationManager.IMPORTANCE_LOW);
        ch.setDescription("Keeps the btether bridge running");
        ch.setShowBadge(false);
        ch.setSound(null, null);
        ch.enableVibration(false);
        nm.createNotificationChannel(ch);
    }

    private Notification buildNotification() {
        Intent setupIntent = new Intent(this, SetupActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        PendingIntent contentPi = PendingIntent.getActivity(this, 0, setupIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        Intent clipIntent = new Intent(this, ClipboardReadActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
        PendingIntent clipPi = PendingIntent.getActivity(this, 1, clipIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        PendingIntent stopRingPi = PendingIntent.getService(this, 2,
                new Intent(this, BtetherService.class).setAction(ACTION_STOP_RING),
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        PendingIntent stopPi = PendingIntent.getService(this, 3,
                new Intent(this, BtetherService.class).setAction(ACTION_STOP),
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);

        String text = statusLine();
        return new Notification.Builder(this, CHANNEL_ID)
                .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
                .setContentTitle("btether" + (AppState.peerConnected ? " · Mac connected" : ""))
                .setContentText(text)
                .setStyle(new Notification.BigTextStyle().bigText(text))
                .setContentIntent(contentPi)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setCategory(Notification.CATEGORY_SERVICE)
                .addAction(new Notification.Action.Builder(
                        Icon.createWithResource(this, android.R.drawable.ic_menu_edit), "Send clipboard", clipPi).build())
                .addAction(new Notification.Action.Builder(
                        Icon.createWithResource(this, android.R.drawable.ic_lock_silent_mode_off), "Stop ring", stopRingPi).build())
                .addAction(new Notification.Action.Builder(
                        Icon.createWithResource(this, android.R.drawable.ic_menu_close_clear_cancel), "Stop", stopPi).build())
                .build();
    }

    private String statusLine() {
        String core = coreReady ? ("core v" + AppState.coreVersion) : AppState.coreState;
        String peer = AppState.peerConnected ? ("connected " + AppState.peerAddress) : "waiting for Mac";
        String listening = (transport != null && transport.isListening()) ? ("port " + transport.getPort()) : "not listening";
        return "Core: " + core + " · " + listening + " · " + peer + (AppState.ringing ? " · RINGING" : "");
    }

    private void updateNotification() {
        Handler h = mainHandler;
        if (h == null || destroyed) return;
        h.post(() -> {
            if (destroyed) return;
            try {
                NotificationManager nm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
                if (nm != null) nm.notify(NOTIFICATION_ID, buildNotification());
            } catch (Throwable t) {
                Log.w(TAG, "notification update failed: " + t);
            }
        });
    }

    // ------------------------------------------------------------------ util

    private static String abbreviate(String s) {
        if (s == null) return "null";
        return s.length() <= 300 ? s : s.substring(0, 300) + "...";
    }

    private static String shortMessage(Throwable t) {
        if (t == null) return "unknown";
        String m = t.getMessage();
        return (m == null || m.isEmpty()) ? t.getClass().getSimpleName() : m;
    }
}
