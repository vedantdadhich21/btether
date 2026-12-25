package com.vedantdadhich.btether;

import android.app.PendingIntent;
import android.appwidget.AppWidgetManager;
import android.appwidget.AppWidgetProvider;
import android.content.Context;
import android.content.Intent;
import android.widget.RemoteViews;

/**
 * Home-screen widget: one tap sends the current clipboard to the Mac. The tap target launches
 * ClipboardReadActivity (transparent, gains focus so Android allows the clipboard read), which
 * hands the text to BtetherService — the btether app itself never needs to be opened.
 */
public class ClipboardWidgetProvider extends AppWidgetProvider {

    @Override
    public void onUpdate(Context context, AppWidgetManager manager, int[] appWidgetIds) {
        for (int widgetId : appWidgetIds) {
            RemoteViews views = new RemoteViews(context.getPackageName(), R.layout.widget_clipboard);
            Intent intent = new Intent(context, ClipboardReadActivity.class)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION);
            PendingIntent pi = PendingIntent.getActivity(context, 4201, intent,
                    PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
            views.setOnClickPendingIntent(R.id.widget_send, pi);
            manager.updateAppWidget(widgetId, views);
        }
        super.onUpdate(context, manager, appWidgetIds);
    }
}
