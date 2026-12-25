package com.vedantdadhich.btether;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.WindowManager;
import android.widget.FrameLayout;

import org.json.JSONException;
import org.json.JSONObject;

/**
 * Fully transparent, non-exported activity launched from the foreground notification's
 * "Send clipboard" action. Android 10+ only lets the focused app read the clipboard, so we wait
 * for window focus, read the primary clip's text once, hand it to Blood as a clipboard event,
 * and finish immediately. Times out after 2s if focus never arrives (e.g. keyguard).
 */
public class ClipboardReadActivity extends Activity {
    private static final String TAG = "btether-clip";
    private static final long FOCUS_TIMEOUT_MS = 2000L;

    private final Handler handler = new Handler(Looper.getMainLooper());
    private boolean handled;

    private final Runnable timeout = new Runnable() {
        @Override
        public void run() {
            if (handled) return;
            Log.w(TAG, "no window focus within " + FOCUS_TIMEOUT_MS + "ms; finishing without reading clipboard");
            handled = true;
            finish();
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        // Prevent the translucent activity from turning the screen on / showing over keyguard.
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE);
        setContentView(new FrameLayout(this));
        handler.postDelayed(timeout, FOCUS_TIMEOUT_MS);
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) readAndSend();
    }

    private void readAndSend() {
        if (handled) return;
        handled = true;
        handler.removeCallbacks(timeout);
        String text = "";
        try {
            text = readClipText(this);
        } catch (Throwable t) {
            Log.w(TAG, "clipboard read failed: " + t);
        }
        if (text == null || text.isEmpty()) {
            finish();
            return;
        }
        if (BtetherService.shouldIgnoreLocalClip(text)) {
            Log.d(TAG, "clipboard equals last Mac-set text; not echoing back");
            finish();
            return;
        }
        final String clipText = text;
        if (!AppState.serviceRunning) {
            // Tile/widget tapped while the service is stopped: restart it first (user-initiated
            // from a foreground activity, so the FGS start is allowed), then post shortly after
            // so BtetherService.onCreate has registered its instance.
            try {
                startForegroundService(new Intent(this, BtetherService.class));
                Log.i(TAG, "started BtetherService for clipboard send");
            } catch (Throwable t) {
                Log.w(TAG, "could not start service for clipboard send: " + t);
            }
            handler.postDelayed(new Runnable() {
                @Override
                public void run() {
                    postClipboard(clipText);
                    finish();
                }
            }, 800L);
            return;
        }
        postClipboard(clipText);
        finish();
    }

    private void postClipboard(String text) {
        try {
            JSONObject ev = new JSONObject();
            ev.put("type", "clipboard");
            ev.put("text", text);
            BtetherService.postEvent(ev);
        } catch (JSONException e) {
            Log.w(TAG, "clipboard event: " + e);
        }
    }

    @Override
    protected void onDestroy() {
        handler.removeCallbacks(timeout);
        super.onDestroy();
    }

    /** Reads the primary clip's text (coerced), or "" if empty/unavailable. Caller must be focused. */
    public static String readClipText(Context ctx) {
        try {
            ClipboardManager cm = (ClipboardManager) ctx.getApplicationContext()
                    .getSystemService(Context.CLIPBOARD_SERVICE);
            if (cm == null) return "";
            ClipData clip = cm.getPrimaryClip();
            if (clip == null || clip.getItemCount() == 0) return "";
            ClipData.Item item = clip.getItemAt(0);
            if (item == null) return "";
            CharSequence cs = item.coerceToText(ctx);
            return cs == null ? "" : cs.toString();
        } catch (Throwable t) {
            Log.w(TAG, "readClipText failed: " + t);
            return "";
        }
    }
}
