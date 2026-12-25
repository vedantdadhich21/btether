package com.vedantdadhich.btether.helper;

import android.app.RemoteInput;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.Bundle;
import android.util.Log;

public class ReplyReceiver extends BroadcastReceiver {
    @Override public void onReceive(Context ctx, Intent intent) {
        Bundle r = RemoteInput.getResultsFromIntent(intent);
        String text = r == null ? "<no-results>" : String.valueOf(r.getCharSequence("reply_text"));
        Log.i(TestActivity.TAG, "HELPER_REPLY=" + text);
    }
}
