package com.aplier.phonebridge;

import android.inputmethodservice.InputMethodService;
import android.view.View;
import android.view.KeyEvent;
import android.os.SystemClock;
import android.view.inputmethod.InputConnection;

public final class RemoteInputMethodService extends InputMethodService {
    static volatile RemoteInputMethodService current;

    @Override public void onCreate() {
        super.onCreate();
        current = this;
    }

    @Override public void onDestroy() {
        if (current == this) current = null;
        super.onDestroy();
    }

    @Override public View onCreateInputView() {
        View view = new View(this);
        view.setMinimumHeight(1);
        return view;
    }

    static boolean commit(String text) {
        RemoteInputMethodService service = current;
        if (service == null) return false;
        InputConnection connection = service.getCurrentInputConnection();
        return connection != null && connection.commitText(text, 1);
    }

    static boolean performCommand(String command) {
        RemoteInputMethodService service = current;
        if (service == null) return false;
        InputConnection connection = service.getCurrentInputConnection();
        if (connection == null) return false;
        if ("selectAll".equals(command)) return connection.performContextMenuAction(android.R.id.selectAll);
        if ("copy".equals(command)) return connection.performContextMenuAction(android.R.id.copy);
        if ("cut".equals(command)) return connection.performContextMenuAction(android.R.id.cut);
        if ("paste".equals(command)) return connection.performContextMenuAction(android.R.id.paste);
        if ("undo".equals(command)) {
            long now = SystemClock.uptimeMillis();
            int meta = KeyEvent.META_CTRL_ON | KeyEvent.META_CTRL_LEFT_ON;
            boolean down = connection.sendKeyEvent(new KeyEvent(now, now, KeyEvent.ACTION_DOWN,
                    KeyEvent.KEYCODE_Z, 0, meta));
            boolean up = connection.sendKeyEvent(new KeyEvent(now, SystemClock.uptimeMillis(), KeyEvent.ACTION_UP,
                    KeyEvent.KEYCODE_Z, 0, meta));
            return down && up;
        }
        return false;
    }
}
