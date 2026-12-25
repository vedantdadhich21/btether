package com.vedantdadhich.btether;

import android.Manifest;
import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.provider.Settings;
import android.text.InputType;
import android.text.TextUtils;
import android.util.Log;
import android.view.View;
import android.view.ViewGroup;
import android.view.inputmethod.InputMethodManager;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import org.json.JSONException;
import org.json.JSONObject;

import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.util.ArrayList;
import java.util.Enumeration;
import java.util.List;

/**
 * Single programmatic screen (no XML resources): status, permission helpers, start/stop, phone
 * identity + Mac config snippet, tests, clipboard push and optional Mac fingerprint pin.
 */
public class SetupActivity extends Activity {
    private static final String TAG = "btether-setup";
    private static final int REQ_POST_NOTIFICATIONS = 1001;
    private static final int MATCH = ViewGroup.LayoutParams.MATCH_PARENT;
    private static final int WRAP = ViewGroup.LayoutParams.WRAP_CONTENT;

    private final Handler ui = new Handler(Looper.getMainLooper());
    private SharedPreferences prefs;

    private TextView statusView;
    private TextView deviceIdView;
    private TextView fingerprintView;
    private TextView ipView;
    private TextView configView;
    private TextView resultView;
    private EditText pinEdit;
    private CheckBox bootCheck;
    private TextView keyboardView;
    private TextView listenerHintView;

    private ClipboardManager clipboardManager;
    private String deviceId = "";
    private String fingerprint = "";
    private String lastIps = "";
    private String lastSeenClip;
    private String skipClipEcho;
    private boolean resumed;
    private boolean focusClipPending;

    private final ClipboardManager.OnPrimaryClipChangedListener clipListener =
            new ClipboardManager.OnPrimaryClipChangedListener() {
                @Override
                public void onPrimaryClipChanged() {
                    onClipboardChanged();
                }
            };

    private final Runnable poller = new Runnable() {
        @Override
        public void run() {
            if (!resumed) return;
            refreshStatus();
            ui.postDelayed(this, 1000L);
        }
    };

    /** Runs once per resume after the window actually holds focus (clipboard reads need it). */
    private final Runnable clipFocusRunnable = new Runnable() {
        @Override
        public void run() {
            if (!resumed || !focusClipPending) return;
            if (!hasWindowFocus()) {
                ui.postDelayed(this, 120L);
                return;
            }
            focusClipPending = false;
            sendCurrentClipboardIfNew(false);
        }
    };

    // ------------------------------------------------------------------ lifecycle

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        prefs = Identity.prefs(this);
        deviceId = Identity.getDeviceId(this);
        buildUi();
        loadPinAndBootPrefs();
        loadIdentityAsync();
    }

    @Override
    protected void onResume() {
        super.onResume();
        resumed = true;
        clipboardManager = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
        if (clipboardManager != null) {
            try {
                clipboardManager.addPrimaryClipChangedListener(clipListener);
            } catch (Throwable t) {
                Log.w(TAG, "clipboard listener: " + t);
            }
        }
        focusClipPending = true;
        refreshStatus();
        ui.removeCallbacks(poller);
        ui.postDelayed(poller, 1000L);
        ui.removeCallbacks(clipFocusRunnable);
        ui.post(clipFocusRunnable);
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        // While this Activity is focused the package may read the clipboard (Android 10+),
        // so pick up text copied in other apps when the user switches back to btether.
        if (hasFocus && resumed && focusClipPending) ui.post(clipFocusRunnable);
    }

    @Override
    protected void onPause() {
        resumed = false;
        focusClipPending = false;
        ui.removeCallbacks(poller);
        ui.removeCallbacks(clipFocusRunnable);
        if (clipboardManager != null) {
            try {
                clipboardManager.removePrimaryClipChangedListener(clipListener);
            } catch (Throwable ignored) {
            }
        }
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        ui.removeCallbacksAndMessages(null);
        super.onDestroy();
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQ_POST_NOTIFICATIONS) {
            boolean granted = grantResults != null && grantResults.length > 0
                    && grantResults[0] == PackageManager.PERMISSION_GRANTED;
            resultView.setText(granted
                    ? "Notifications permission granted"
                    : "Notifications permission denied — service runs, but notification actions stay hidden");
            refreshStatus();
        }
    }

    // ------------------------------------------------------------------ UI construction

    private int dp(int v) {
        return (int) (v * getResources().getDisplayMetrics().density + 0.5f);
    }

    private void buildUi() {
        ScrollView scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        scroll.setBackgroundColor(0xFFF7F8FA);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        int pad = dp(20);
        root.setPadding(pad, pad, pad, pad);
        scroll.addView(root, new ScrollView.LayoutParams(MATCH, WRAP));

        TextView title = new TextView(this);
        title.setText("btether");
        title.setTextSize(28);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setTextColor(0xFF111111);
        root.addView(title);

        TextView sub = new TextView(this);
        sub.setText("Blood-powered KDE Connect v8 bridge · phone side");
        sub.setTextSize(13);
        sub.setTextColor(0xFF607D8B);
        addWithBottom(root, sub, 12);

        statusView = new TextView(this);
        statusView.setTextSize(13);
        statusView.setTypeface(Typeface.MONOSPACE);
        statusView.setTextColor(0xFF263238);
        statusView.setBackgroundColor(0xFFECEFF1);
        int sp = dp(12);
        statusView.setPadding(sp, sp, sp, sp);
        statusView.setText("Loading status…");
        addWithBottom(root, statusView, 16);

        section(root, "Service", 4);
        button(root, "Start btether service", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                startBridge();
            }
        });
        button(root, "Stop btether service", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                stopBridge();
            }
        });

        bootCheck = new CheckBox(this);
        bootCheck.setText("Start on boot (BOOT_COMPLETED receiver)");
        bootCheck.setTextSize(14);
        bootCheck.setOnCheckedChangeListener((buttonView, isChecked) -> {
            prefs.edit().putBoolean(Identity.KEY_START_ON_BOOT, isChecked).apply();
            resultView.setText(isChecked ? "Start on boot enabled" : "Start on boot disabled");
        });
        addWithBottom(root, bootCheck, 8);

        section(root, "Permissions", 12);
        button(root, "Grant notification access", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                openNotificationAccessSettings();
            }
        });
        button(root, "Allow notifications (Android 13+)", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                requestNotificationPermission();
            }
        });
        button(root, "Ignore battery optimization", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                requestIgnoreBatteryOptimization();
            }
        });
        listenerHintView = mono("", 12);
        listenerHintView.setBackgroundColor(0xFFFFFFFF);
        listenerHintView.setPadding(sp, sp, sp, sp);
        addWithBottom(root, listenerHintView, 8);
        button(root, "Open App info (restricted settings help)", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                openAppInfo();
            }
        });

        section(root, "Keyboard (automatic clipboard sync)", 12);
        keyboardView = mono("", 12);
        keyboardView.setBackgroundColor(0xFFFFFFFF);
        keyboardView.setPadding(sp, sp, sp, sp);
        addWithBottom(root, keyboardView, 8);
        button(root, "Open keyboard settings", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                openKeyboardSettings();
            }
        });
        button(root, "Choose keyboard", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                chooseKeyboard();
            }
        });

        section(root, "This phone (put into the Mac config)", 12);
        deviceIdView = mono("deviceId: " + deviceId, 12);
        addWithBottom(root, deviceIdView, 6);
        fingerprintView = mono("cert SHA-256: (loading…)", 12);
        addWithBottom(root, fingerprintView, 6);
        ipView = mono("local IPv4: …", 12);
        addWithBottom(root, ipView, 8);

        configView = mono("", 12);
        configView.setBackgroundColor(0xFFFFFFFF);
        configView.setPadding(sp, sp, sp, sp);
        addWithBottom(root, configView, 8);
        button(root, "Copy Mac config", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                copyMacConfig();
            }
        });

        section(root, "Clipboard & Blood", 12);
        button(root, "Send clipboard now", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                sendClipboardNow();
            }
        });
        button(root, "Test Blood native version", new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                testBloodNative();
            }
        });

        section(root, "Optional: pin the Mac certificate", 12);
        LinearLayout pinLine = new LinearLayout(this);
        pinLine.setOrientation(LinearLayout.HORIZONTAL);
        pinLine.setLayoutParams(new LinearLayout.LayoutParams(MATCH, WRAP));
        pinEdit = new EditText(this);
        pinEdit.setHint("mac_fp: SHA-256 hex (optional)");
        pinEdit.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        pinEdit.setSingleLine(true);
        pinEdit.setTextSize(12);
        pinEdit.setTypeface(Typeface.MONOSPACE);
        pinLine.addView(pinEdit, new LinearLayout.LayoutParams(0, WRAP, 1f));
        Button savePin = new Button(this);
        savePin.setText("Save");
        savePin.setAllCaps(false);
        savePin.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                saveMacPin();
            }
        });
        pinLine.addView(savePin, new LinearLayout.LayoutParams(WRAP, WRAP));
        Button clearPin = new Button(this);
        clearPin.setText("Clear");
        clearPin.setAllCaps(false);
        clearPin.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                clearMacPin();
            }
        });
        pinLine.addView(clearPin, new LinearLayout.LayoutParams(WRAP, WRAP));
        addWithBottom(root, pinLine, 4);

        TextView pinHint = new TextView(this);
        pinHint.setText("Empty = pin the first Mac that completes TLS automatically (shown here and in status). Set a fingerprint to require a specific Mac; Clear forgets it so the next Mac is pinned. A mismatching certificate is rejected during the TLS handshake.");
        pinHint.setTextSize(11);
        pinHint.setTextColor(0xFF78909C);
        addWithBottom(root, pinHint, 8);

        section(root, "Last result", 12);
        resultView = new TextView(this);
        resultView.setTextSize(12);
        resultView.setTypeface(Typeface.MONOSPACE);
        resultView.setTextColor(0xFF37474F);
        resultView.setBackgroundColor(0xFFFFF8E1);
        resultView.setPadding(sp, sp, sp, sp);
        resultView.setText("Ready.");
        addWithBottom(root, resultView, 16);

        setContentView(scroll);
        updateIdentityViews();
    }

    private void addWithBottom(LinearLayout root, View v, int bottomDp) {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(MATCH, WRAP);
        lp.bottomMargin = dp(bottomDp);
        root.addView(v, lp);
    }

    private void section(LinearLayout root, String label, int topDp) {
        TextView tv = new TextView(this);
        tv.setText(label);
        tv.setTextSize(12);
        tv.setTypeface(Typeface.DEFAULT_BOLD);
        tv.setTextColor(0xFF546E7A);
        tv.setAllCaps(true);
        tv.setLetterSpacing(0.08f);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(MATCH, WRAP);
        lp.topMargin = dp(topDp);
        lp.bottomMargin = dp(6);
        root.addView(tv, lp);
    }

    private Button button(LinearLayout root, String label, View.OnClickListener listener) {
        Button b = new Button(this);
        b.setText(label);
        b.setAllCaps(false);
        b.setOnClickListener(listener);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(MATCH, WRAP);
        lp.bottomMargin = dp(8);
        root.addView(b, lp);
        return b;
    }

    private TextView mono(String text, int sizeSp) {
        TextView tv = new TextView(this);
        tv.setText(text);
        tv.setTextSize(sizeSp);
        tv.setTypeface(Typeface.MONOSPACE);
        tv.setTextColor(0xFF263238);
        tv.setTextIsSelectable(true);
        return tv;
    }

    private void loadPinAndBootPrefs() {
        String pin = prefs.getString(Identity.KEY_MAC_FP, "");
        if (pinEdit != null) pinEdit.setText(pin);
        if (bootCheck != null) bootCheck.setChecked(prefs.getBoolean(Identity.KEY_START_ON_BOOT, false));
    }

    private void loadIdentityAsync() {
        new Thread(() -> {
            String fp = "";
            String err = null;
            try {
                fp = Identity.sha256Fingerprint(Identity.getOrCreateCertificate(SetupActivity.this));
            } catch (Throwable t) {
                err = String.valueOf(t);
            }
            final String ffp = fp;
            final String ferr = err;
            runOnUiThread(() -> {
                if (isFinishing() || isDestroyed()) return;
                fingerprint = ffp;
                if (ferr != null) {
                    resultView.setText("Identity keystore error: " + ferr);
                }
                updateIdentityViews();
            });
        }, "btether-identity").start();
    }

    private String configText() {
        String fp = fingerprint.isEmpty() ? "<generating…>" : fingerprint;
        List<String> ips = localIpv4List();
        String ip = ips.isEmpty() ? "<phone-ip>" : ips.get(0);
        StringBuilder sb = new StringBuilder();
        // btether's Mac config parser is literal: key=value with no spaces or quotes.
        sb.append("# ~/.config/btether/config — merge these three keys, then restart btether\n");
        sb.append("peer_id=").append(deviceId).append('\n');
        sb.append("peer_fp=").append(fp).append('\n');
        sb.append("peer_ip=").append(ip).append('\n');
        return sb.toString();
    }

    private void updateIdentityViews() {
        if (deviceIdView != null) deviceIdView.setText("deviceId: " + deviceId);
        if (fingerprintView != null) {
            fingerprintView.setText("cert SHA-256: " + (fingerprint.isEmpty() ? "(unavailable / generating…)" : fingerprint));
        }
        List<String> ips = localIpv4List();
        String joined = ips.isEmpty() ? "(no Wi-Fi/IPv4 yet)" : TextUtils.join(", ", ips);
        lastIps = joined;
        if (ipView != null) ipView.setText("local IPv4: " + joined);
        if (configView != null) configView.setText(configText());
    }

    // ------------------------------------------------------------------ status

    private void refreshStatus() {
        if (statusView == null) return;
        StringBuilder sb = new StringBuilder();
        sb.append("Service: ").append(AppState.serviceRunning ? "RUNNING" : "stopped").append('\n');
        sb.append("Core: ").append(AppState.coreState);
        if (AppState.coreState.startsWith("ready") && AppState.coreVersion >= 0) {
            sb.append(" (nativeVersion=").append(AppState.coreVersion).append(')');
        } else if (AppState.coreVersion >= 0) {
            sb.append(" · libbtether.so nativeVersion=").append(AppState.coreVersion);
        }
        sb.append('\n');
        sb.append("TLS listener: ");
        if (AppState.listening) {
            sb.append("listening on 0.0.0.0:").append(AppState.port);
        } else {
            sb.append("not listening");
            if (!AppState.listenError.isEmpty()) sb.append(" (").append(AppState.listenError).append(')');
        }
        sb.append('\n');
        sb.append("Mac peer: ");
        if (AppState.peerConnected) {
            sb.append("CONNECTED ").append(AppState.peerAddress);
            if (!AppState.peerFingerprint.isEmpty()) sb.append("\n          fp=").append(AppState.peerFingerprint);
        } else {
            sb.append("not connected");
        }
        sb.append('\n');

        boolean nlsEnabled = NotificationService.isListenerEnabled(this);
        sb.append("Notification access: ").append(nlsEnabled ? "granted" : "NOT granted")
                .append(" · ").append(AppState.nlsConnected ? "listener bound" : "listener not bound").append('\n');
        if (listenerHintView != null) {
            listenerHintView.setText(nlsEnabled
                    ? "Notification access is on — phone notifications will appear on your Mac."
                    : "If the notification-access switch stays off: Android blocks sideloaded apps here. "
                            + "Tap \"Open App info\" below → ⋮ (top right) → Allow restricted settings, "
                            + "then enable btether in Notification access again.");
        }
        sb.append("Notifications permission: ").append(hasNotificationPermission() ? "granted" : "NOT granted").append('\n');

        boolean ignoring = false;
        try {
            PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
            ignoring = pm != null && pm.isIgnoringBatteryOptimizations(getPackageName());
        } catch (Throwable ignored) {
        }
        sb.append("Battery optimization: ").append(ignoring ? "ignored (ok)" : "active (may kill background)").append('\n');
        boolean imeEnabled = isOurImeEnabled();
        boolean imeSelected = isOurImeSelected();
        sb.append("btether keyboard: ");
        sb.append(imeSelected ? "SELECTED (auto clipboard on)"
                : imeEnabled ? "enabled — tap Choose keyboard to select" : "not enabled");
        sb.append('\n');
        if (keyboardView != null) {
            keyboardView.setText(imeSelected
                    ? "Automatic clipboard sync is ON: copies in any app go straight to the Mac."
                            + "\nSwitching to another keyboard turns background sync off"
                            + " (focused / one-tap paths still work)."
                    : "To sync copies automatically in the background:\n"
                            + "1. Tap Open keyboard settings and enable btether.\n"
                            + "2. Tap Choose keyboard and select btether.\n"
                            + "Android only allows background clipboard reads for the selected keyboard.");
        }
        sb.append("Find-phone ring: ").append(AppState.ringing ? "RINGING" : "idle");
        if (!AppState.lastBattery.isEmpty()) sb.append(" · ").append(AppState.lastBattery);
        if (!AppState.lastError.isEmpty()) sb.append("\nLast error: ").append(AppState.lastError);
        statusView.setText(sb.toString());

        // Show an automatically pinned (trust-on-first-use) Mac fingerprint in the pin field.
        if (pinEdit != null && !pinEdit.hasFocus()) {
            String storedPin = prefs.getString(Identity.KEY_MAC_FP, "");
            String shownPin = pinEdit.getText() == null ? "" : pinEdit.getText().toString().trim();
            if (!storedPin.isEmpty() && shownPin.isEmpty()) pinEdit.setText(storedPin);
        }

        List<String> ips = localIpv4List();
        String joined = ips.isEmpty() ? "(no Wi-Fi/IPv4 yet)" : TextUtils.join(", ", ips);
        if (!joined.equals(lastIps)) updateIdentityViews();
    }

    private boolean hasNotificationPermission() {
        if (Build.VERSION.SDK_INT < 33) return true;
        return checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED;
    }

    // ------------------------------------------------------------------ actions

    private void startBridge() {
        try {
            Intent i = new Intent(this, BtetherService.class);
            startForegroundService(i);
            resultView.setText("startForegroundService(BtetherService) sent");
        } catch (Throwable t) {
            resultView.setText("Start failed: " + t);
        }
    }

    private void stopBridge() {
        try {
            stopService(new Intent(this, BtetherService.class));
            resultView.setText("stopService(BtetherService) sent");
        } catch (Throwable t) {
            resultView.setText("Stop failed: " + t);
        }
    }

    private void openNotificationAccessSettings() {
        ComponentName cn = new ComponentName(this, NotificationService.class);
        try {
            Intent detail = new Intent(Settings.ACTION_NOTIFICATION_LISTENER_DETAIL_SETTINGS);
            detail.putExtra(Settings.EXTRA_NOTIFICATION_LISTENER_COMPONENT_NAME, cn.flattenToString());
            startActivity(detail);
            return;
        } catch (Throwable t) {
            Log.w(TAG, "detail settings unavailable: " + t);
        }
        try {
            startActivity(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS));
        } catch (Throwable t) {
            resultView.setText("Cannot open notification access settings: " + t);
        }
    }

    private void requestNotificationPermission() {
        if (Build.VERSION.SDK_INT < 33) {
            resultView.setText("POST_NOTIFICATIONS is only needed on Android 13+");
            return;
        }
        if (hasNotificationPermission()) {
            resultView.setText("Notifications permission already granted");
            return;
        }
        requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, REQ_POST_NOTIFICATIONS);
    }

    private boolean isOurImeEnabled() {
        try {
            String list = Settings.Secure.getString(getContentResolver(),
                    Settings.Secure.ENABLED_INPUT_METHODS);
            return list != null && list.contains(getPackageName() + "/");
        } catch (Throwable t) {
            return false;
        }
    }

    private boolean isOurImeSelected() {
        try {
            String def = Settings.Secure.getString(getContentResolver(),
                    Settings.Secure.DEFAULT_INPUT_METHOD);
            return def != null && def.startsWith(getPackageName() + "/");
        } catch (Throwable t) {
            return false;
        }
    }

    private void openKeyboardSettings() {
        try {
            startActivity(new Intent(Settings.ACTION_INPUT_METHOD_SETTINGS));
        } catch (Throwable t) {
            resultView.setText("Cannot open keyboard settings: " + t);
        }
    }

    private void chooseKeyboard() {
        try {
            InputMethodManager imm =
                    (InputMethodManager) getSystemService(Context.INPUT_METHOD_SERVICE);
            if (imm != null) {
                imm.showInputMethodPicker();
            } else {
                resultView.setText("Input method manager unavailable");
            }
        } catch (Throwable t) {
            resultView.setText("Cannot show keyboard picker: " + t);
        }
    }

    private void openAppInfo() {
        try {
            Intent i = new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.parse("package:" + getPackageName()));
            startActivity(i);
        } catch (Throwable t) {
            resultView.setText("Cannot open App info: " + t);
        }
    }

    private void requestIgnoreBatteryOptimization() {
        try {
            Intent i = new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:" + getPackageName()));
            startActivity(i);
        } catch (Throwable t) {
            try {
                startActivity(new Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS));
            } catch (Throwable t2) {
                resultView.setText("Cannot open battery optimization settings: " + t2);
            }
        }
    }

    private void copyMacConfig() {
        String cfg = configText();
        ClipboardManager cm = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
        if (cm == null) {
            resultView.setText("Clipboard service unavailable");
            return;
        }
        skipClipEcho = cfg; // do not bounce our own config text to the Mac as a clipboard event
        try {
            cm.setPrimaryClip(ClipData.newPlainText("btether config", cfg));
            resultView.setText("Mac config copied to clipboard");
        } catch (Throwable t) {
            resultView.setText("Copy failed: " + t);
        }
    }

    private void sendClipboardNow() {
        focusClipPending = false;
        ui.removeCallbacks(clipFocusRunnable);
        sendCurrentClipboardIfNew(true);
    }

    /** Reads the clipboard while focused and posts it to Blood unless already seen/echoed. */
    private void sendCurrentClipboardIfNew(boolean manual) {
        String text = ClipboardReadActivity.readClipText(this);
        if (text == null || text.isEmpty()) {
            if (manual) resultView.setText("Clipboard is empty or has no text");
            return;
        }
        if (skipClipEcho != null && skipClipEcho.equals(text)) {
            skipClipEcho = null;
            lastSeenClip = text;
            return;
        }
        if (BtetherService.shouldIgnoreLocalClip(text)) return;
        // No last-seen suppression here: Blood keeps its own last-clipboard dedupe and resets
        // it on reconnect, so text copied before the Mac connected is still sent on focus.
        try {
            JSONObject ev = new JSONObject();
            ev.put("type", "clipboard");
            ev.put("text", text);
            lastSeenClip = text;
            BtetherService.postEvent(ev);
            if (manual) {
                resultView.setText("Clipboard event posted (" + text.length() + " chars)"
                        + (AppState.serviceRunning ? "" : " — service not running, dropped"));
            }
        } catch (JSONException e) {
            if (manual) resultView.setText("Clipboard event error: " + e);
            else Log.w(TAG, "clipboard event: " + e);
        }
    }

    private void testBloodNative() {
        resultView.setText("Testing libbtether.so…");
        new Thread(() -> {
            boolean loaded = BloodCore.isLibraryLoaded();
            int v = BloodCore.version();
            final String msg;
            if (!loaded) {
                msg = "libbtether.so failed to load (System.loadLibrary threw)";
            } else if (v < 0) {
                msg = "libbtether.so loaded but nativeVersion() missing or failed";
            } else {
                msg = "Blood nativeVersion() = " + v + " (libbtether.so loaded)";
            }
            runOnUiThread(() -> {
                if (!isFinishing() && !isDestroyed()) resultView.setText(msg);
            });
        }, "btether-test").start();
    }

    private void saveMacPin() {
        String pin = pinEdit.getText() == null ? "" : pinEdit.getText().toString().trim();
        String norm = Identity.normalizePin(pin);
        if (!pin.isEmpty() && !norm.matches("[0-9a-f]{64}")) {
            resultView.setText("Pin must be a SHA-256 fingerprint: 64 hex chars (':' separators allowed)");
            return;
        }
        if (pin.isEmpty()) prefs.edit().remove(Identity.KEY_MAC_FP).commit();
        else prefs.edit().putString(Identity.KEY_MAC_FP, pin).commit();
        resultView.setText(pin.isEmpty()
                ? "Mac pin cleared (next Mac connection will be pinned on first use)"
                : "Mac pin saved: " + norm);
    }

    private void clearMacPin() {
        prefs.edit().remove(Identity.KEY_MAC_FP).commit();
        pinEdit.setText("");
        resultView.setText("Mac pin cleared (next Mac connection will be pinned on first use)");
    }

    // ------------------------------------------------------------------ clipboard listener

    private void onClipboardChanged() {
        if (!resumed) return;
        String text = ClipboardReadActivity.readClipText(this);
        if (text == null || text.isEmpty()) return;
        if (skipClipEcho != null && skipClipEcho.equals(text)) {
            skipClipEcho = null;
            lastSeenClip = text;
            return;
        }
        if (BtetherService.shouldIgnoreLocalClip(text)) return;
        if (text.equals(lastSeenClip)) return;
        lastSeenClip = text;
        try {
            JSONObject ev = new JSONObject();
            ev.put("type", "clipboard");
            ev.put("text", text);
            BtetherService.postEvent(ev);
        } catch (JSONException e) {
            Log.w(TAG, "clipboard event: " + e);
        }
    }

    // ------------------------------------------------------------------ network

    private static List<String> localIpv4List() {
        List<String> out = new ArrayList<>();
        try {
            Enumeration<NetworkInterface> ifs = NetworkInterface.getNetworkInterfaces();
            while (ifs != null && ifs.hasMoreElements()) {
                NetworkInterface ni;
                try {
                    ni = ifs.nextElement();
                    if (ni == null || !ni.isUp() || ni.isLoopback()) continue;
                } catch (Throwable t) {
                    continue;
                }
                try {
                    Enumeration<InetAddress> addrs = ni.getInetAddresses();
                    while (addrs != null && addrs.hasMoreElements()) {
                        InetAddress a = addrs.nextElement();
                        if (a instanceof Inet4Address && !a.isLoopbackAddress()) {
                            out.add(a.getHostAddress());
                            break;
                        }
                    }
                } catch (Throwable ignored) {
                }
            }
        } catch (Throwable ignored) {
        }
        return out;
    }
}
