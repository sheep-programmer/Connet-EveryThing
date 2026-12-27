package dev.cet.qa;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.Service;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioTrack;
import android.os.IBinder;
import android.os.Process;
import android.os.Build;
import org.json.JSONObject;
import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;

/** A real capturable MEDIA source in the test APK, not in the target app UID. */
public final class ToneService extends Service {
    private volatile boolean stopped;
    private volatile AudioTrack track;
    private Thread worker;
    @Override public IBinder onBind(Intent intent) { return null; }
    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        if (Build.VERSION.SDK_INT < 29) { stopSelf(); return START_NOT_STICKY; }
        if (worker != null) return START_NOT_STICKY;
        getSystemService(NotificationManager.class).createNotificationChannel(
            new NotificationChannel("cet_qa_tone", "音频验收", NotificationManager.IMPORTANCE_LOW));
        Notification notice = new Notification.Builder(this, "cet_qa_tone")
            .setSmallIcon(android.R.drawable.ic_media_play).setContentTitle("CET 音频验收")
            .setContentText("正在播放有界测试信号，完成后自动停止").setOngoing(true).build();
        startForeground(4310, notice, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK);
        final String nonce = intent.getStringExtra("nonce");
        worker = new Thread(() -> {
            AudioTrack player = null;
            try {
                final int rate = 48000, frames = rate * 24;
                short[] pcm = new short[frames];
                for (int i = 0; i < frames; i++)
                    pcm[i] = (short)Math.round(Math.sin(i * 2.0 * Math.PI * 440.0 / rate) * 6000.0);
                AudioAttributes attrs = new AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                    .setAllowedCapturePolicy(AudioAttributes.ALLOW_CAPTURE_BY_ALL).build();
                player = new AudioTrack.Builder().setAudioAttributes(attrs)
                    .setAudioFormat(new AudioFormat.Builder().setSampleRate(rate)
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                    .setBufferSizeInBytes(pcm.length * 2).setTransferMode(AudioTrack.MODE_STATIC).build();
                if (player.write(pcm, 0, pcm.length, AudioTrack.WRITE_BLOCKING) != pcm.length)
                    throw new IllegalStateException("tone write incomplete");
                track = player;
                player.play();
                JSONObject ready = new JSONObject().put("nonce", nonce).put("uid", Process.myUid());
                try (FileOutputStream out = openFileOutput("tone-ready.json", MODE_PRIVATE)) {
                    out.write(ready.toString().getBytes(StandardCharsets.UTF_8));
                }
                long end = System.nanoTime() + 26_000_000_000L;
                while (!stopped && player.getPlaybackHeadPosition() < frames && System.nanoTime() < end)
                    Thread.sleep(20);
            } catch (Exception error) {
                android.util.Log.e("CET_TONE", "test source failed", error);
            } finally {
                track = null;
                if (player != null) { try { player.stop(); } catch (Exception ignored) {} player.release(); }
                stopSelf();
            }
        }, "cet-qa-tone");
        worker.start();
        return START_NOT_STICKY;
    }
    @Override public void onDestroy() {
        stopped = true;
        AudioTrack player = track;
        if (player != null) { try { player.stop(); } catch (Exception ignored) {} }
        stopForeground(STOP_FOREGROUND_REMOVE);
        super.onDestroy();
    }
}
