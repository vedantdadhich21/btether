package com.vedantdadhich.btether;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.util.Log;

/**
 * Optional autostart: only starts the foreground service after boot if the user enabled
 * "Start on boot" in SetupActivity (pref start_on_boot, default false).
 */
public class BootReceiver extends BroadcastReceiver {
    private static final String TAG = "btether-boot";

    @Override
    public void onReceive(Context context, Intent intent) {
        if (context == null || intent == null) return;
        if (!Intent.ACTION_BOOT_COMPLETED.equals(intent.getAction())) return;
        try {
            boolean enabled = Identity.prefs(context).getBoolean(Identity.KEY_START_ON_BOOT, false);
            if (!enabled) return;
            Intent svc = new Intent(context.getApplicationContext(), BtetherService.class);
            context.getApplicationContext().startForegroundService(svc);
            Log.i(TAG, "BOOT_COMPLETED: startForegroundService requested");
        } catch (Throwable t) {
            Log.w(TAG, "BOOT_COMPLETED start failed: " + t);
        }
    }
}
