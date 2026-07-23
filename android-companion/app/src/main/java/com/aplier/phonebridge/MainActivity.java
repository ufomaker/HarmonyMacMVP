package com.aplier.phonebridge;

import android.app.Activity;
import android.os.Bundle;
import android.view.Gravity;
import android.widget.TextView;

public final class MainActivity extends Activity {
    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        TextView text = new TextView(this);
        text.setText("手机镜像输入桥已安装\n\n连接 Mac 后，可直接使用 Mac 中文输入法。\n服务由电脑端自动启用。");
        text.setTextSize(20);
        text.setGravity(Gravity.CENTER);
        text.setPadding(48, 48, 48, 48);
        setContentView(text);
    }
}
