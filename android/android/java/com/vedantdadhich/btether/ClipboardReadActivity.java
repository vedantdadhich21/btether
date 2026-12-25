package com.vedantdadhich.btether;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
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
        try {
            String text = readClipText(this);
            if (text != null && !text.isEmpty()) {
                if (BtetherService.shouldIgnoreLocalClip(text)) {
                    Log.d(TAG, "clipboard equals last Mac-set text; not echoing back");
                } else {
                    JSONObject ev = new JSONObject();
                    ev.put("type", "clipboard");
                    ev.put("text", text);
                    BtetherService.postEvent(ev);
                }
            }
        } catch (JSONException e) {
            Log.w(TAG, "clipboard event: " + e);
        } catch (Throwable t) {
            Log.w(TAG, "clipboard read failed: " + t);
        }
        finish();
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
