package com.vedantdadhich.btether;

import android.app.PendingIntent;
import android.content.Intent;
import android.graphics.drawable.Icon;
import android.os.Build;
import android.service.quicksettings.Tile;
import android.service.quicksettings.TileService;
import android.util.Log;

/**
 * Quick Settings tile ("Send clipboard") for the notification shade. Tapping it launches the
 * transparent ClipboardReadActivity, which gains window focus, reads the clipboard and hands
 * it to the Mac via BtetherService — no need to open the btether app.
 */
public class ClipboardTileService extends TileService {
    private static final String TAG = "btether-tile";

    @Override
    public void onTileAdded() {
        super.onTileAdded();
        refreshTile();
    }

    @Override
    public void onStartListening() {
        super.onStartListening();
        refreshTile();
    }

    private void refreshTile() {
        try {
            Tile t = getQsTile();
            if (t == null) return;
            t.setLabel("Send clipboard");
            t.setIcon(Icon.createWithResource(this, android.R.drawable.ic_menu_send));
            if (Build.VERSION.SDK_INT >= 33) {
                try {
                    t.setSubtitle("btether");
                } catch (Throwable ignored) {
                }
            }
            t.setState(Tile.STATE_INACTIVE);
            t.updateTile();
        } catch (Throwable err) {
            Log.w(TAG, "refreshTile failed: " + err);
        }
    }

    @Override
    public void onClick() {
        super.onClick();
        try {
            Intent intent = new Intent(this, ClipboardReadActivity.class)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
            PendingIntent pi = PendingIntent.getActivity(this, 4101, intent,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            if (Build.VERSION.SDK_INT >= 34) {
                startActivityAndCollapse(pi);
            } else {
                //noinspection deprecation
                startActivityAndCollapse(intent);
            }
            Log.i(TAG, "tile clicked, clipboard reader launched");
        } catch (Throwable t) {
            Log.w(TAG, "tile click failed: " + t);
        }
    }
}
