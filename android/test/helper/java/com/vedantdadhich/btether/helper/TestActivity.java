package com.vedantdadhich.btether.helper;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.RemoteInput;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.graphics.drawable.Icon;
import android.media.MediaMetadata;
import android.media.session.MediaSession;
import android.media.session.PlaybackState;
import android.os.Bundle;
import android.util.Log;

/** Test-only app: owns a real MediaSession and posts a replyable notification for btether tests. */
public class TestActivity extends Activity {
    static final String TAG = "BTETHER_HELPER";
    static final String CHANNEL = "helper";
    static final String ACTION_REPLY = "com.vedantdadhich.btether.helper.REPLY";
    static MediaSession sSession;
    static NotificationManager sNm;

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        sNm = (NotificationManager) getSystemService(Context.NOTIFICATION_SERVICE);
        sNm.createNotificationChannel(new NotificationChannel(CHANNEL, "helper", NotificationManager.IMPORTANCE_HIGH));
        setupMedia();
        postReplyable();
        handleCopyExtra(getIntent());
        setContentView(new android.widget.TextView(this) {{ setText("btether test helper running\nMediaSession + replyable notification"); setTextSize(18); }});
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handleCopyExtra(intent);
    }

    private void handleCopyExtra(Intent intent) {
        if (intent == null) return;
        String copy = intent.getStringExtra("copy");
        if (copy == null) return;
        ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
        if (cm != null) {
            cm.setPrimaryClip(ClipData.newPlainText("helper", copy));
            Log.i(TAG, "HELPER_SET_CLIP=" + copy);
        }
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (!hasFocus) return;
        try {
            ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            ClipData clip = cm == null ? null : cm.getPrimaryClip();
            String text = "";
            if (clip != null && clip.getItemCount() > 0 && clip.getItemAt(0) != null) {
                CharSequence cs = clip.getItemAt(0).coerceToText(this);
                text = cs == null ? "" : cs.toString();
            }
            Log.i(TAG, "HELPER_CLIPBOARD=" + text);
        } catch (Throwable t) {
            Log.i(TAG, "HELPER_CLIPBOARD_ERROR=" + t);
        }
    }

    private void setupMedia() {
        if (sSession != null) return;
        sSession = new MediaSession(this, "btether-helper-session");
        sSession.setCallback(new MediaSession.Callback() {
            @Override public void onPlay() { Log.i(TAG, "HELPER_MEDIA_PLAY"); state(PlaybackState.STATE_PLAYING, 1000L); }
            @Override public void onPause() { Log.i(TAG, "HELPER_MEDIA_PAUSE"); state(PlaybackState.STATE_PAUSED, 2000L); }
            @Override public void onSkipToNext() { Log.i(TAG, "HELPER_MEDIA_NEXT"); meta("Test Song 2"); state(PlaybackState.STATE_PLAYING, 0L); }
            @Override public void onSkipToPrevious() { Log.i(TAG, "HELPER_MEDIA_PREV"); meta("Test Song"); state(PlaybackState.STATE_PLAYING, 0L); }
            @Override public void onStop() { Log.i(TAG, "HELPER_MEDIA_STOP"); state(PlaybackState.STATE_STOPPED, 0L); }
        });
        meta("Test Song");
        sSession.setPlaybackState(new PlaybackState.Builder()
                .setActions(PlaybackState.ACTION_PLAY | PlaybackState.ACTION_PAUSE | PlaybackState.ACTION_PLAY_PAUSE
                        | PlaybackState.ACTION_SKIP_TO_NEXT | PlaybackState.ACTION_SKIP_TO_PREVIOUS
                        | PlaybackState.ACTION_STOP | PlaybackState.ACTION_SEEK_TO)
                .setState(PlaybackState.STATE_PAUSED, 1000L, 1f).build());
        sSession.setActive(true);
        Log.i(TAG, "HELPER_MEDIA_SESSION_ACTIVE");
    }

    private void meta(String title) {
        sSession.setMetadata(new MediaMetadata.Builder()
                .putString(MediaMetadata.METADATA_KEY_TITLE, title)
                .putString(MediaMetadata.METADATA_KEY_ARTIST, "Test Artist")
                .putString(MediaMetadata.METADATA_KEY_ALBUM, "Test Album")
                .putLong(MediaMetadata.METADATA_KEY_DURATION, 180000L)
                .build());
    }

    private void state(int st, long pos) {
        sSession.setPlaybackState(new PlaybackState.Builder()
                .setActions(PlaybackState.ACTION_PLAY | PlaybackState.ACTION_PAUSE | PlaybackState.ACTION_PLAY_PAUSE
                        | PlaybackState.ACTION_SKIP_TO_NEXT | PlaybackState.ACTION_SKIP_TO_PREVIOUS
                        | PlaybackState.ACTION_STOP | PlaybackState.ACTION_SEEK_TO)
                .setState(st, pos, st == PlaybackState.STATE_PLAYING ? 1f : 0f).build());
    }

    private void postReplyable() {
        RemoteInput ri = new RemoteInput.Builder("reply_text").setLabel("Reply").build();
        Intent reply = new Intent(this, ReplyReceiver.class).setAction(ACTION_REPLY);
        PendingIntent pi = PendingIntent.getBroadcast(this, 7, reply,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_MUTABLE);
        Notification.Action act = new Notification.Action.Builder(
                Icon.createWithResource(this, android.R.drawable.ic_menu_send), "Reply", pi).addRemoteInput(ri).build();
        Notification n = new Notification.Builder(this, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setContentTitle("Helper message")
                .setContentText("Reply to me")
                .addAction(act)
                .build();
        sNm.notify(4242, n);
        Log.i(TAG, "HELPER_NOTIFICATION_POSTED");
    }
}
