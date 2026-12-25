package com.vedantdadhich.btether;

import android.app.Activity;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.OpenableColumns;
import android.util.Log;
import android.view.Gravity;
import android.view.ViewGroup;
import android.widget.FrameLayout;
import android.widget.TextView;
import android.widget.Toast;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.ArrayList;
import java.util.List;

/**
 * Android share-sheet target ("btether" appears when sharing files/text from any app).
 * Copies shared streams to a temp file in the background, hands them to BtetherService's
 * send queue (or sends shared text directly), shows a brief toast and finishes; the actual
 * transfer continues in the foreground service.
 */
public class ShareActivity extends Activity {
    private static final String TAG = "btether-share";

    private final Handler handler = new Handler(Looper.getMainLooper());

    private static final class Extracted {
        final List<BtetherService.ShareItem> items = new ArrayList<>();
        String text;
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(0xAA000000);
        TextView tv = new TextView(this);
        tv.setText("Sending to Mac…");
        tv.setTextColor(0xFFFFFFFF);
        tv.setTextSize(16);
        FrameLayout.LayoutParams lp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.gravity = Gravity.CENTER;
        root.addView(tv, lp);
        setContentView(root);

        final Intent intent = getIntent();
        Thread th = new Thread(new Runnable() {
            @Override
            public void run() {
                Extracted result;
                try {
                    result = extract(intent);
                } catch (Throwable t) {
                    Log.w(TAG, "share extract failed: " + t);
                    result = new Extracted();
                }
                final Extracted f = result;
                handler.post(new Runnable() {
                    @Override
                    public void run() {
                        dispatch(f);
                    }
                });
            }
        }, "btether-share-copy");
        th.setDaemon(true);
        th.start();
    }

    private void dispatch(Extracted r) {
        if (r.items.isEmpty() && r.text == null) {
            Toast.makeText(this, "btether: nothing to share", Toast.LENGTH_SHORT).show();
            finish();
            return;
        }
        Runnable sendNow = new Runnable() {
            @Override
            public void run() {
                if (!r.items.isEmpty()) {
                    BtetherService.sendSharedFiles(r.items);
                    Toast.makeText(ShareActivity.this,
                            "Sending " + r.items.size() + (r.items.size() == 1 ? " file" : " files") + " to Mac…",
                            Toast.LENGTH_SHORT).show();
                } else {
                    BtetherService.sendSharedText(r.text);
                    Toast.makeText(ShareActivity.this, "Text sent to Mac", Toast.LENGTH_SHORT).show();
                }
                finish();
            }
        };
        if (AppState.serviceRunning) {
            sendNow.run();
        } else {
            try {
                startForegroundService(new Intent(this, BtetherService.class));
                Log.i(TAG, "started BtetherService for share send");
            } catch (Throwable t) {
                Log.w(TAG, "could not start service for share send: " + t);
            }
            handler.postDelayed(sendNow, 900L);
        }
    }

    @SuppressWarnings("deprecation")
    private Extracted extract(Intent intent) {
        Extracted r = new Extracted();
        List<Uri> uris = new ArrayList<>();
        String action = intent.getAction();
        if (Intent.ACTION_SEND_MULTIPLE.equals(action)) {
            ArrayList<Uri> list = intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM);
            if (list != null) uris.addAll(list);
        }
        Object extra = intent.getParcelableExtra(Intent.EXTRA_STREAM);
        if (extra instanceof Uri) uris.add((Uri) extra);
        if (uris.isEmpty() && intent.getData() != null) uris.add(intent.getData());

        File dir = new File(getCacheDir(), "shared");
        dir.mkdirs();
        for (Uri uri : uris) {
            String name = BtetherService.sanitizeFileName(queryDisplayName(uri));
            File tmp = new File(dir, uniqueName(dir, name));
            InputStream in = null;
            OutputStream out = null;
            try {
                in = getContentResolver().openInputStream(uri);
                if (in == null) continue;
                out = new FileOutputStream(tmp);
                byte[] buf = new byte[65536];
                int n;
                while ((n = in.read(buf)) > 0) {
                    out.write(buf, 0, n);
                }
                out.flush();
                r.items.add(new BtetherService.ShareItem(tmp, name, true));
                Log.i(TAG, "share file ready " + name + " bytes=" + tmp.length());
            } catch (Throwable t) {
                Log.w(TAG, "share copy failed for " + uri + ": " + t);
                tmp.delete();
            } finally {
                closeQuietly(in);
                closeQuietly(out);
            }
        }
        if (r.items.isEmpty()) {
            String txt = intent.getStringExtra(Intent.EXTRA_TEXT);
            if (txt != null && !txt.trim().isEmpty()) r.text = txt;
        }
        return r;
    }

    private String queryDisplayName(Uri uri) {
        Cursor c = null;
        try {
            c = getContentResolver().query(uri, new String[]{OpenableColumns.DISPLAY_NAME},
                    null, null, null);
            if (c != null && c.moveToFirst()) {
                int idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME);
                if (idx >= 0) {
                    String v = c.getString(idx);
                    if (v != null && !v.trim().isEmpty()) return v;
                }
            }
        } catch (Throwable ignored) {
        } finally {
            if (c != null) c.close();
        }
        String seg = uri.getLastPathSegment();
        return seg != null ? Uri.decode(seg) : "shared-file";
    }

    private static String uniqueName(File dir, String name) {
        if (!new File(dir, name).exists()) return name;
        return System.currentTimeMillis() + "-" + name;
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
}
