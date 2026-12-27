package dev.cet.qa;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;
import android.os.Handler;
import android.widget.TextView;

/** Test-only, separate ordinary UID. It never records or injects input. */
public final class ToneActivity extends Activity {
    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        TextView text = new TextView(this);
        text.setText("CET 音频验收 · 440 Hz\n仅播放有界测试信号");
        setContentView(text);
        Intent service = new Intent(this, ToneService.class)
            .putExtra("nonce", getIntent().getStringExtra("nonce"));
        startForegroundService(service);
        new Handler(getMainLooper()).postDelayed(this::finish, 350);
    }
}
