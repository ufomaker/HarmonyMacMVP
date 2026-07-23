package com.aplier.phonebridge;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

public final class TextInputReceiver extends BroadcastReceiver {
    @Override public void onReceive(Context context, Intent intent) {
        String action = intent.getAction();
        boolean committed;
        if ("com.aplier.phonebridge.INPUT_TEXT".equals(action)) {
            String text = intent.getStringExtra("text");
            committed = text != null && RemoteInputMethodService.commit(text);
        } else if ("com.aplier.phonebridge.INPUT_COMMAND".equals(action)) {
            String command = intent.getStringExtra("command");
            committed = command != null && RemoteInputMethodService.performCommand(command);
        } else {
            return;
        }
        setResultCode(committed ? 0 : 1);
        setResultData(committed ? "committed" : "input method inactive");
    }
}
