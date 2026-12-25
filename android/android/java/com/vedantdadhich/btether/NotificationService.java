package com.vedantdadhich.btether;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.RemoteInput;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.media.MediaMetadata;
import android.media.session.MediaController;
import android.media.session.MediaSessionManager;
import android.media.session.PlaybackState;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.net.Uri;
import android.provider.Settings;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import android.util.Log;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicLong;

/**
 * NotificationListenerService + media session tracker for btether.
 *
 * - Forwards posted/removed notifications to Blood as {"type":"notification",...} events.
 * - Remembers reply targets (RemoteInput) under ephemeral replyIds.
 * - Tracks the active MediaController and forwards {"type":"media",...} events.
 * - Executes dismiss/reply/media actions requested by Blood.
 */
public class NotificationService extends NotificationListenerService {
    private static final String TAG = "btether-nls";
    private static final int MAX_REPLY_TARGETS = 128;
    private static final int MAX_PENDING_DISMISS = 64;

    private static volatile NotificationService sInstance;
    private static final AtomicLong REPLY_SEQ = new AtomicLong(1);
    private static final Object PENDING_LOCK = new Object();
    private static final LinkedHashSet<String> PENDING_DISMISS = new LinkedHashSet<>();

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final Object replyLock = new Object();
    private final LinkedHashMap<String, ReplyTarget> replyTargets = new LinkedHashMap<>();

    // Media session state (main thread only).
    private MediaSessionManager mediaSessionManager;
    private MediaSessionManager.OnActiveSessionsChangedListener sessionsListener;
    private ComponentName listenerComponent;
    private MediaController.Callback mediaCallback;
    private final List<MediaController> controllers = new ArrayList<>();
    private MediaController currentController;
    private String lastMediaJson = "";
    private boolean mediaRegistered;

    // Album artwork cache (main thread only): JPEG bytes served to the Mac on request.
    // Only the compressed JPEG + a cheap fingerprint key are retained — never the full-size
    // source bitmap — and re-encoding is skipped while the fingerprint is unchanged.
    private byte[] lastArtJpeg;
    private String lastArtUrl = "";
    private String lastArtKey = "";

    // PackageManager label lookups per package (notifications can arrive frequently).
    private final Map<String, String> appLabelCache = new HashMap<>();

    private static final class ReplyTarget {
        final String key;
        final Notification.Action action;
        final RemoteInput[] inputs;

        ReplyTarget(String key, Notification.Action action, RemoteInput[] inputs) {
            this.key = key;
            this.action = action;
            this.inputs = inputs;
        }
    }

    // ------------------------------------------------------------------ lifecycle

    @Override
    public void onListenerConnected() {
        super.onListenerConnected();
        sInstance = this;
        AppState.nlsConnected = true;
        mainHandler.post(() -> {
            if (sInstance != this) return;
            flushPendingDismiss();
            seedActiveNotifications();
            registerMediaSessions();
        });
    }

    @Override
    public void onListenerDisconnected() {
        if (sInstance == this) sInstance = null;
        AppState.nlsConnected = false;
        mainHandler.post(this::unregisterMediaSessions);
        // Self-heal: OEM battery managers and updates can drop the listener binding even though
        // the user left notification access on. Ask the system to rebind shortly after.
        mainHandler.postDelayed(new Runnable() {
            @Override
            public void run() {
                if (!AppState.nlsConnected && sInstance == null) {
                    try {
                        requestRebind(new ComponentName(NotificationService.this,
                                NotificationService.class));
                        Log.i(TAG, "requested listener rebind after disconnect");
                    } catch (Throwable t) {
                        Log.w(TAG, "requestRebind failed: " + t);
                    }
                }
            }
        }, 3000L);
        super.onListenerDisconnected();
    }

    @Override
    public void onDestroy() {
        if (sInstance == this) sInstance = null;
        AppState.nlsConnected = false;
        unregisterMediaSessions();
        super.onDestroy();
    }

    // ------------------------------------------------------------------ notifications

    @Override
    public void onNotificationPosted(StatusBarNotification sbn) {
        handlePosted(sbn, null);
    }

    @Override
    public void onNotificationPosted(StatusBarNotification sbn, RankingMap rankingMap) {
        handlePosted(sbn, rankingMap);
    }

    @Override
    public void onNotificationRemoved(StatusBarNotification sbn, RankingMap rankingMap) {
        if (sbn == null) return;
        String key = sbn.getKey();
        removeReplyTargets(key);

        // Blood event contract (ws/apps/btether/src/engine.blood): {"type":"notification_removed","id":<key>}
        JSONObject ev = new JSONObject();
        try {
            ev.put("type", "notification_removed");
            ev.put("id", key);
            ev.put("key", key);
            ev.put("package", nz(sbn.getPackageName()));
        } catch (JSONException e) {
            Log.w(TAG, "removed event: " + e);
            return;
        }
        BtetherService.postEvent(ev);
    }

    private void seedActiveNotifications() {
        StatusBarNotification[] active;
        try {
            active = getActiveNotifications();
        } catch (Throwable t) {
            Log.w(TAG, "getActiveNotifications failed: " + t);
            return;
        }
        if (active == null) return;
        RankingMap ranking = null;
        try {
            ranking = getCurrentRanking();
        } catch (Throwable ignored) {
        }
        for (StatusBarNotification sbn : active) {
            handlePosted(sbn, ranking);
        }
    }

    /**
     * "silent" for the Blood notification event: derived from the ranking importance
     * (IMPORTANCE_LOW and below do not make sound), with the legacy priority as fallback.
     */
    private boolean isSilent(StatusBarNotification sbn, RankingMap rankingMap) {
        RankingMap ranking = rankingMap;
        if (ranking == null) {
            try {
                ranking = getCurrentRanking();
            } catch (Throwable ignored) {
            }
        }
        if (ranking != null && sbn != null) {
            try {
                Ranking r = new Ranking();
                if (ranking.getRanking(sbn.getKey(), r)) {
                    int imp = r.getImportance();
                    // Valid importance is >= 0 (IMPORTANCE_UNSPECIFIED is -1000).
                    if (imp >= 0) {
                        return imp <= NotificationManager.IMPORTANCE_LOW;
                    }
                }
            } catch (Throwable ignored) {
            }
        }
        Notification n = sbn != null ? sbn.getNotification() : null;
        return n != null && n.priority <= Notification.PRIORITY_LOW;
    }

    private void handlePosted(StatusBarNotification sbn, RankingMap rankingMap) {
        if (sbn == null) return;
        Notification n = sbn.getNotification();
        if (n == null) return;
        String pkg = nz(sbn.getPackageName());
        if (pkg.equals(getPackageName())) return; // never forward our own foreground notification
        if ((n.flags & Notification.FLAG_GROUP_SUMMARY) != 0) return; // skip group summaries
        Bundle ex = n.extras;
        if (ex == null) return;

        String title = str(ex.getCharSequence(Notification.EXTRA_TITLE));
        if (title.isEmpty()) title = str(ex.getCharSequence(Notification.EXTRA_TITLE_BIG));
        String bigText = str(ex.getCharSequence(Notification.EXTRA_BIG_TEXT));
        String text = str(ex.getCharSequence(Notification.EXTRA_TEXT));
        if (text.isEmpty()) text = bigText;
        if (text.isEmpty()) text = str(ex.getCharSequence(Notification.EXTRA_SUMMARY_TEXT));
        if (text.isEmpty()) {
            CharSequence[] lines = ex.getCharSequenceArray(Notification.EXTRA_TEXT_LINES);
            if (lines != null && lines.length > 0) {
                StringBuilder sb = new StringBuilder();
                for (CharSequence line : lines) {
                    String s = str(line);
                    if (s.isEmpty()) continue;
                    if (sb.length() > 0) sb.append('\n');
                    sb.append(s);
                }
                text = sb.toString();
            }
        }
        if (title.isEmpty() && text.isEmpty()) return; // nothing useful to show/announce

        String app = appLabel(pkg);
        if (app.isEmpty()) app = pkg;

        // Blood event contract (ws/apps/btether/src/engine.blood): type="notification", id,
        // app/appName, title, text, time, silent, replyId.
        try {
            JSONObject ev = new JSONObject();
            ev.put("type", "notification");
            ev.put("id", sbn.getKey());
            ev.put("key", sbn.getKey());
            ev.put("package", pkg);
            ev.put("app", app);
            ev.put("appName", app);
            ev.put("title", title);
            ev.put("text", text);
            if (!bigText.isEmpty() && !bigText.equals(text)) ev.put("bigText", bigText);
            ev.put("time", sbn.getPostTime());
            ev.put("silent", isSilent(sbn, rankingMap));
            String category = str(n.category);
            if (!category.isEmpty()) ev.put("category", category);
            boolean ongoing;
            boolean clearable;
            try {
                ongoing = sbn.isOngoing();
                clearable = sbn.isClearable();
            } catch (Throwable t) {
                ongoing = (n.flags & Notification.FLAG_ONGOING_EVENT) != 0;
                clearable = (n.flags & Notification.FLAG_NO_CLEAR) == 0 && !ongoing;
            }
            ev.put("ongoing", ongoing);
            ev.put("clearable", clearable);
            String replyId = registerReplyTarget(sbn, n);
            if (replyId != null) ev.put("replyId", replyId);
            BtetherService.postEvent(ev);
        } catch (JSONException e) {
            Log.w(TAG, "posted event: " + e);
        }
    }

    /** Registers the first action that has a RemoteInput; returns the ephemeral replyId or null. */
    private String registerReplyTarget(StatusBarNotification sbn, Notification n) {
        if (n.actions == null || n.actions.length == 0) return null;
        for (Notification.Action action : n.actions) {
            if (action == null) continue;
            RemoteInput[] inputs = null;
            try {
                inputs = action.getRemoteInputs();
            } catch (Throwable t) {
                // Not allowed / malformed; try the next action.
            }
            if (inputs == null || inputs.length == 0) continue;
            String resultKey = null;
            for (RemoteInput ri : inputs) {
                if (ri == null) continue;
                if (resultKey == null) resultKey = ri.getResultKey();
                if (ri.getAllowFreeFormInput()) {
                    resultKey = ri.getResultKey();
                    break;
                }
            }
            if (resultKey == null) continue;

            String replyId = "r-" + REPLY_SEQ.getAndIncrement() + "-"
                    + Integer.toHexString(nz(sbn.getKey()).hashCode());
            ReplyTarget target = new ReplyTarget(nz(sbn.getKey()), action, inputs);
            synchronized (replyLock) {
                replyTargets.put(replyId, target);
                while (replyTargets.size() > MAX_REPLY_TARGETS) {
                    Iterator<Map.Entry<String, ReplyTarget>> it = replyTargets.entrySet().iterator();
                    if (!it.hasNext()) break;
                    it.next();
                    it.remove();
                }
            }
            return replyId;
        }
        return null;
    }

    private void removeReplyTargets(String key) {
        if (key == null) return;
        synchronized (replyLock) {
            Iterator<Map.Entry<String, ReplyTarget>> it = replyTargets.entrySet().iterator();
            while (it.hasNext()) {
                if (key.equals(it.next().getValue().key)) it.remove();
            }
        }
    }

    // ------------------------------------------------------------------ notification actions (Blood -> Android)

    /** Dismisses a notification by StatusBarNotification key. Queued if the listener is not bound. */
    public static void dismiss(String key) {
        if (key == null || key.isEmpty()) return;
        NotificationService s = sInstance;
        if (s == null) {
            synchronized (PENDING_LOCK) {
                if (PENDING_DISMISS.size() >= MAX_PENDING_DISMISS) {
                    Iterator<String> it = PENDING_DISMISS.iterator();
                    if (it.hasNext()) {
                        it.next();
                        it.remove();
                    }
                }
                PENDING_DISMISS.add(key);
            }
            Log.i(TAG, "dismiss queued (listener not bound)");
            return;
        }
        s.mainHandler.post(() -> {
            try {
                s.cancelNotification(key);
            } catch (Throwable t) {
                Log.w(TAG, "cancelNotification failed: " + t);
            }
        });
    }

    private void flushPendingDismiss() {
        List<String> keys;
        synchronized (PENDING_LOCK) {
            if (PENDING_DISMISS.isEmpty()) return;
            keys = new ArrayList<>(PENDING_DISMISS);
            PENDING_DISMISS.clear();
        }
        for (String key : keys) {
            try {
                cancelNotification(key);
            } catch (Throwable t) {
                Log.w(TAG, "queued cancelNotification failed: " + t);
            }
        }
    }

    /** Sends a text reply for a previously announced replyId. */
    public static void reply(String replyId, String message) {
        if (replyId == null || replyId.isEmpty() || message == null) return;
        NotificationService s = sInstance;
        if (s == null) {
            Log.w(TAG, "reply dropped (listener not bound): " + replyId);
            return;
        }
        s.mainHandler.post(() -> s.doReply(replyId, message));
    }

    private void doReply(String replyId, String message) {
        ReplyTarget target;
        synchronized (replyLock) {
            target = replyTargets.get(replyId);
        }
        if (target == null) {
            Log.w(TAG, "reply target expired or unknown: " + replyId);
            return;
        }
        try {
            String resultKey = null;
            for (RemoteInput ri : target.inputs) {
                if (ri == null) continue;
                if (resultKey == null) resultKey = ri.getResultKey();
                if (ri.getAllowFreeFormInput()) {
                    resultKey = ri.getResultKey();
                    break;
                }
            }
            if (resultKey == null) {
                Log.w(TAG, "reply target has no result key");
                return;
            }
            Intent fillIn = new Intent();
            Bundle results = new Bundle();
            results.putCharSequence(resultKey, message);
            RemoteInput.addResultsToIntent(target.inputs, fillIn, results);
            try {
                RemoteInput.setResultsSource(fillIn, RemoteInput.SOURCE_FREE_FORM_INPUT);
            } catch (Throwable ignored) {
            }
            target.action.actionIntent.send(this, 0, fillIn);
            Log.i(TAG, "reply sent via " + replyId);
        } catch (Throwable t) {
            Log.w(TAG, "reply failed: " + t);
        }
    }

    // ------------------------------------------------------------------ media sessions

    private void registerMediaSessions() {
        unregisterMediaSessions();
        try {
            mediaSessionManager = (MediaSessionManager) getSystemService(Context.MEDIA_SESSION_SERVICE);
            if (mediaSessionManager == null) return;
            listenerComponent = new ComponentName(this, NotificationService.class);
            mediaCallback = new MediaController.Callback() {
                @Override
                public void onPlaybackStateChanged(PlaybackState state) {
                    publishMedia(false);
                }

                @Override
                public void onMetadataChanged(MediaMetadata metadata) {
                    publishMedia(false);
                }

                @Override
                public void onSessionDestroyed() {
                    publishMedia(false);
                }

                @Override
                public void onSessionEvent(String event, Bundle extras) {
                    publishMedia(false);
                }
            };
            sessionsListener = new MediaSessionManager.OnActiveSessionsChangedListener() {
                @Override
                public void onActiveSessionsChanged(List<MediaController> list) {
                    refreshControllers(list);
                    publishMedia(false);
                }
            };
            mediaSessionManager.addOnActiveSessionsChangedListener(sessionsListener, listenerComponent, mainHandler);
            mediaRegistered = true;
            refreshControllers(mediaSessionManager.getActiveSessions(listenerComponent));
            publishMedia(false);
        } catch (Throwable t) {
            Log.w(TAG, "media session access unavailable: " + t);
            // Leave partially registered state cleaned up on next attempt / disconnect.
        }
    }

    private void unregisterMediaSessions() {
        try {
            if (mediaSessionManager != null && sessionsListener != null) {
                mediaSessionManager.removeOnActiveSessionsChangedListener(sessionsListener);
            }
        } catch (Throwable ignored) {
        }
        try {
            if (mediaCallback != null) {
                for (MediaController mc : controllers) {
                    try {
                        mc.unregisterCallback(mediaCallback);
                    } catch (Throwable ignored) {
                    }
                }
            }
        } catch (Throwable ignored) {
        }
        controllers.clear();
        currentController = null;
        sessionsListener = null;
        mediaSessionManager = null;
        mediaCallback = null;
        mediaRegistered = false;
    }

    private void refreshControllers(List<MediaController> fresh) {
        if (mediaCallback != null) {
            for (MediaController mc : controllers) {
                try {
                    mc.unregisterCallback(mediaCallback);
                } catch (Throwable ignored) {
                }
            }
        }
        controllers.clear();
        if (fresh != null) {
            for (MediaController mc : fresh) {
                if (mc == null) continue;
                controllers.add(mc);
                if (mediaCallback != null) {
                    try {
                        mc.registerCallback(mediaCallback, mainHandler);
                    } catch (Throwable t) {
                        Log.w(TAG, "registerCallback failed: " + t);
                    }
                }
            }
        }
        if (currentController != null && !controllers.contains(currentController)) currentController = null;
    }

    private MediaController pickController() {
        MediaController firstAny = null;
        MediaController pausedWithMeta = null;
        for (MediaController mc : controllers) {
            if (mc == null) continue;
            if (firstAny == null) firstAny = mc;
            PlaybackState st = null;
            MediaMetadata md = null;
            try {
                st = mc.getPlaybackState();
                md = mc.getMetadata();
            } catch (Throwable ignored) {
            }
            if (st != null && st.getState() == PlaybackState.STATE_PLAYING) return mc;
            if (pausedWithMeta == null && md != null) {
                String t = nz(md.getString(MediaMetadata.METADATA_KEY_TITLE));
                String d = nz(md.getString(MediaMetadata.METADATA_KEY_DISPLAY_TITLE));
                if (!t.isEmpty() || !d.isEmpty()) pausedWithMeta = mc;
            }
        }
        return pausedWithMeta != null ? pausedWithMeta : firstAny;
    }

    /** Sends the current media snapshot (deduped unless force=true). */
    private void publishMedia(boolean force) {
        try {
            MediaController mc = pickController();
            currentController = mc;
            JSONObject ev = buildMediaEvent(mc);
            String json = ev.toString();
            if (!force && json.equals(lastMediaJson)) return;
            lastMediaJson = json;
            BtetherService.postEvent(ev);
        } catch (Throwable t) {
            Log.w(TAG, "publishMedia failed: " + t);
        }
    }

    private JSONObject buildMediaEvent(MediaController mc) throws JSONException {
        JSONObject ev = new JSONObject();
        ev.put("type", "media");
        ev.put("player", "btether");
        ev.put("active", mc != null);
        if (mc == null) {
            clearArtworkCache();
            ev.put("title", "");
            ev.put("artist", "");
            ev.put("album", "");
            ev.put("playing", false);
            ev.put("pos", 0L);
            ev.put("length", 0L);
            ev.put("canPlay", false);
            ev.put("canPause", false);
            ev.put("canNext", false);
            ev.put("canPrev", false);
            ev.put("canSeek", false);
            ev.put("albumArtUrl", "");
            return ev;
        }

        String title = "";
        String artist = "";
        String album = "";
        String artUrl = "";
        long length = 0L;
        try {
            MediaMetadata md = mc.getMetadata();
            if (md != null) {
                title = nz(md.getString(MediaMetadata.METADATA_KEY_TITLE));
                if (title.isEmpty()) title = nz(md.getString(MediaMetadata.METADATA_KEY_DISPLAY_TITLE));
                artist = nz(md.getString(MediaMetadata.METADATA_KEY_ARTIST));
                if (artist.isEmpty()) artist = nz(md.getString(MediaMetadata.METADATA_KEY_ALBUM_ARTIST));
                if (artist.isEmpty()) artist = nz(md.getString(MediaMetadata.METADATA_KEY_DISPLAY_SUBTITLE));
                album = nz(md.getString(MediaMetadata.METADATA_KEY_ALBUM));
                length = md.getLong(MediaMetadata.METADATA_KEY_DURATION);
                artUrl = ensureArtwork(md);
            } else {
                clearArtworkCache();
            }
        } catch (Throwable t) {
            Log.w(TAG, "media metadata read failed: " + t);
        }

        PlaybackState st = null;
        try {
            st = mc.getPlaybackState();
        } catch (Throwable ignored) {
        }
        boolean playing = st != null && st.getState() == PlaybackState.STATE_PLAYING;
        long pos = st != null ? st.getPosition() : 0L;
        if (st != null && playing && st.getLastPositionUpdateTime() > 0L) {
            long delta = SystemClock.elapsedRealtime() - st.getLastPositionUpdateTime();
            if (delta > 0L) pos += delta;
        }
        if (pos < 0L) pos = 0L;
        if (length > 0L && pos > length) pos = length;
        long actions = st != null ? st.getActions() : 0L;
        boolean canPlay = (actions & (PlaybackState.ACTION_PLAY | PlaybackState.ACTION_PAUSE
                | PlaybackState.ACTION_PLAY_PAUSE)) != 0L;
        // MPRIS-style players report canPause alongside canPlay; Blood also reads "canPause".
        boolean canPause = canPlay
                || (actions & (PlaybackState.ACTION_PAUSE | PlaybackState.ACTION_PLAY_PAUSE)) != 0L;
        boolean canNext = (actions & PlaybackState.ACTION_SKIP_TO_NEXT) != 0L;
        boolean canPrev = (actions & PlaybackState.ACTION_SKIP_TO_PREVIOUS) != 0L;
        boolean canSeek = (actions & (PlaybackState.ACTION_SEEK_TO | PlaybackState.ACTION_FAST_FORWARD
                | PlaybackState.ACTION_REWIND)) != 0L;

        ev.put("title", title);
        ev.put("artist", artist);
        ev.put("album", album);
        ev.put("playing", playing);
        ev.put("pos", pos);
        ev.put("length", Math.max(0L, length));
        ev.put("canPlay", canPlay);
        ev.put("canPause", canPause);
        ev.put("canNext", canNext);
        ev.put("canPrev", canPrev);
        ev.put("canSeek", canSeek);
        ev.put("state", st != null ? st.getState() : -1);
        ev.put("albumArtUrl", artUrl);
        ev.put("package", nz(mc.getPackageName()));
        return ev;
    }

    // ------------------------------------------------------------------ album artwork

    /** JPEG bytes of the current artwork, or null. Called from BtetherService (main thread). */
    public static byte[] currentArtworkJpeg() {
        NotificationService s = sInstance;
        return s == null ? null : s.lastArtJpeg;
    }

    private void clearArtworkCache() {
        lastArtJpeg = null;
        lastArtUrl = "";
        lastArtKey = "";
    }

    /**
     * Returns a stable artwork identifier for the current metadata ("btether://art/<hash>"),
     * downscaling/compressing the bitmap once per distinct artwork. The bytes themselves are
     * served to the Mac later over the payload side channel when it asks for this URL.
     */
    private String ensureArtwork(MediaMetadata md) {
        Bitmap b = readArtworkBitmap(md);
        if (b == null) {
            clearArtworkCache();
            return "";
        }
        String key = artworkKey(md, b);
        if (key.equals(lastArtKey) && lastArtJpeg != null) return lastArtUrl;
        try {
            Bitmap scaled = b;
            int maxDim = Math.max(b.getWidth(), b.getHeight());
            if (maxDim > 512) {
                float s = 512f / maxDim;
                scaled = Bitmap.createScaledBitmap(b,
                        Math.max(1, (int) (b.getWidth() * s)),
                        Math.max(1, (int) (b.getHeight() * s)), true);
            }
            ByteArrayOutputStream bos = new ByteArrayOutputStream();
            boolean encoded = scaled.compress(Bitmap.CompressFormat.JPEG, 82, bos);
            if (scaled != b) scaled.recycle();
            byte[] jpeg = bos.toByteArray();
            if (!encoded || jpeg.length == 0 || jpeg.length > 5_000_000) {
                clearArtworkCache();
                return "";
            }
            String url = "btether://art/" + sha256Hex16(jpeg);
            lastArtKey = key;
            lastArtJpeg = jpeg;
            lastArtUrl = url;
            Log.i(TAG, "album art ready " + url + " bytes=" + jpeg.length
                    + " " + b.getWidth() + "x" + b.getHeight());
            return url;
        } catch (Throwable t) {
            Log.w(TAG, "album art encode failed: " + t);
            clearArtworkCache();
            return "";
        }
    }

    /** Cheap artwork fingerprint: track identity + dimensions + a 4x4 sampled-pixel grid. */
    private String artworkKey(MediaMetadata md, Bitmap b) {
        StringBuilder sb = new StringBuilder(128);
        sb.append(b.getWidth()).append('x').append(b.getHeight()).append('|');
        sb.append(md.getString(MediaMetadata.METADATA_KEY_TITLE)).append('|');
        sb.append(md.getString(MediaMetadata.METADATA_KEY_ARTIST)).append('|');
        sb.append(md.getString(MediaMetadata.METADATA_KEY_ALBUM)).append('|');
        sb.append(md.getLong(MediaMetadata.METADATA_KEY_DURATION)).append('|');
        int w = b.getWidth();
        int h = b.getHeight();
        for (int gy = 0; gy < 4; gy++) {
            for (int gx = 0; gx < 4; gx++) {
                int x = w <= 1 ? 0 : (gx * (w - 1)) / 3;
                int y = h <= 1 ? 0 : (gy * (h - 1)) / 3;
                try {
                    sb.append(Integer.toHexString(b.getPixel(x, y))).append(',');
                } catch (Throwable ignored) {
                }
            }
        }
        return sb.toString();
    }

    private Bitmap readArtworkBitmap(MediaMetadata md) {
        if (md == null) return null;
        try {
            Bitmap b = md.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART);
            if (b == null) b = md.getBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON);
            if (b != null) return b;
            String uriStr = md.getString(MediaMetadata.METADATA_KEY_ALBUM_ART_URI);
            if (uriStr == null || uriStr.isEmpty()) {
                uriStr = md.getString(MediaMetadata.METADATA_KEY_DISPLAY_ICON_URI);
            }
            if (uriStr != null && !uriStr.isEmpty()) {
                return loadBitmapFromUri(Uri.parse(uriStr));
            }
        } catch (Throwable t) {
            Log.w(TAG, "album art read failed: " + t);
        }
        return null;
    }

    private Bitmap loadBitmapFromUri(Uri uri) {
        InputStream in = null;
        try {
            String scheme = uri.getScheme();
            if ("http".equals(scheme) || "https".equals(scheme)) {
                HttpURLConnection conn = (HttpURLConnection) new URL(uri.toString()).openConnection();
                conn.setConnectTimeout(5000);
                conn.setReadTimeout(5000);
                in = conn.getInputStream();
            } else {
                in = getContentResolver().openInputStream(uri);
            }
            if (in == null) return null;
            byte[] bytes = readAllLimited(in, 5_000_000);
            if (bytes == null) return null;
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            BitmapFactory.decodeByteArray(bytes, 0, bytes.length, bounds);
            int maxDim = Math.max(bounds.outWidth, bounds.outHeight);
            int sample = 1;
            while (maxDim / sample > 1024) sample *= 2;
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inSampleSize = sample;
            return BitmapFactory.decodeByteArray(bytes, 0, bytes.length, opts);
        } catch (Throwable t) {
            Log.w(TAG, "album art uri load failed: " + t);
            return null;
        } finally {
            if (in != null) {
                try {
                    in.close();
                } catch (Throwable ignored) {
                }
            }
        }
    }

    private static byte[] readAllLimited(InputStream in, int cap) throws Exception {
        ByteArrayOutputStream bos = new ByteArrayOutputStream();
        byte[] buf = new byte[65536];
        int total = 0;
        int n;
        while ((n = in.read(buf)) > 0) {
            total += n;
            if (total > cap) return null;
            bos.write(buf, 0, n);
        }
        return bos.toByteArray();
    }

    private static String sha256Hex16(byte[] data) {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-256");
            byte[] d = md.digest(data);
            StringBuilder sb = new StringBuilder(16);
            for (int i = 0; i < 8; i++) sb.append(String.format("%02x", d[i] & 0xff));
            return sb.toString();
        } catch (Throwable t) {
            return Integer.toHexString(data.length);
        }
    }

    /** Blood action: media_action {action: Play|Pause|PlayPause|Next|Previous|Stop}. */
    public static void mediaAction(String action) {
        if (action == null || action.isEmpty()) return;
        NotificationService s = sInstance;
        if (s == null) {
            Log.w(TAG, "media_action dropped (listener not bound): " + action);
            return;
        }
        s.mainHandler.post(() -> s.doMediaAction(action));
    }

    private void doMediaAction(String action) {
        try {
            MediaController mc = currentController;
            if (mc == null || !controllers.contains(mc)) mc = pickController();
            if (mc == null) {
                Log.w(TAG, "media_action " + action + ": no active media session");
                publishMedia(true);
                return;
            }
            MediaController.TransportControls tc = mc.getTransportControls();
            PlaybackState st = mc.getPlaybackState();
            boolean playing = st != null && st.getState() == PlaybackState.STATE_PLAYING;
            switch (action) {
                case "Play":
                    tc.play();
                    break;
                case "Pause":
                    tc.pause();
                    break;
                case "PlayPause":
                case "Toggle":
                case "PlayPauseToggle":
                    if (playing) tc.pause();
                    else tc.play();
                    break;
                case "Next":
                case "NextTrack":
                    tc.skipToNext();
                    break;
                case "Previous":
                case "Prev":
                case "PreviousTrack":
                    tc.skipToPrevious();
                    break;
                case "Stop":
                    tc.stop();
                    break;
                default:
                    Log.w(TAG, "unknown media_action: " + action);
                    return;
            }
            // Media callbacks usually fire, but re-publish shortly after so Blood gets the new state.
            mainHandler.postDelayed(() -> publishMedia(true), 300L);
        } catch (Throwable t) {
            Log.w(TAG, "media_action " + action + " failed: " + t);
        }
    }

    // ------------------------------------------------------------------ static helpers

    /** Re-announces currently active notifications (used when a Mac connects). */
    public static void resendActive() {
        NotificationService s = sInstance;
        if (s == null) return;
        s.mainHandler.post(() -> {
            if (sInstance == s) s.seedActiveNotifications();
        });
    }

    /** Forces a media snapshot (battery-on-connect equivalent for media_state_request). */
    public static void publishCurrentMedia(boolean force) {
        NotificationService s = sInstance;
        if (s == null) return;
        s.mainHandler.post(() -> {
            if (sInstance == s) s.publishMedia(force);
        });
    }

    /** True if our NotificationListenerService is listed in Settings > Notification access. */
    public static boolean isListenerEnabled(Context ctx) {
        try {
            ComponentName cn = new ComponentName(ctx.getApplicationContext(), NotificationService.class);
            String flat = cn.flattenToString();
            String enabled = Settings.Secure.getString(ctx.getContentResolver(), "enabled_notification_listeners");
            if (enabled == null || enabled.isEmpty()) return false;
            for (String part : enabled.split(":")) {
                if (flat.equals(part)) return true;
                // Also accept short-component form (pkg/.Class).
                try {
                    ComponentName parsed = ComponentName.unflattenFromString(part);
                    if (parsed != null && parsed.getPackageName().equals(cn.getPackageName())
                            && parsed.getClassName().equals(cn.getClassName())) {
                        return true;
                    }
                } catch (Throwable ignored) {
                }
            }
        } catch (Throwable t) {
            Log.w(TAG, "isListenerEnabled failed: " + t);
        }
        return false;
    }

    private String appLabel(String pkg) {
        String cached = appLabelCache.get(pkg);
        if (cached != null) return cached;
        try {
            PackageManager pm = getPackageManager();
            android.content.pm.ApplicationInfo ai = pm.getApplicationInfo(pkg, 0);
            CharSequence label = pm.getApplicationLabel(ai);
            if (label != null && label.length() > 0) {
                String text = label.toString();
                appLabelCache.put(pkg, text);
                return text;
            }
            return "";
        } catch (Throwable t) {
            return "";
        }
    }

    private static String str(CharSequence cs) {
        return cs == null ? "" : cs.toString().trim();
    }

    private static String nz(String s) {
        return s == null ? "" : s;
    }
}
