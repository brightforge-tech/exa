package com.brightforge.exa.voice;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioFocusRequest;
import android.media.AudioManager;
import android.media.AudioFormat;
import android.media.AudioTrack;
import android.os.SystemClock;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

/** One 24 kHz mono PCM16 stream per engine, owned by a single worker. */
public final class ExaPcmPlayer implements MethodChannel.MethodCallHandler {
    private final MethodChannel channel;
    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private volatile int active;
    private int owner;
    private AudioTrack track;
    private int frames;
    private final AudioManager audio;
    private final Context context;
    private AudioFocusRequest focus;

    public ExaPcmPlayer(BinaryMessenger messenger, Context context) {
        this.context = context.getApplicationContext();
        audio = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
        channel = new MethodChannel(messenger, "com.brightforge.exa/pcm");
        channel.setMethodCallHandler(this);
    }

    @Override public void onMethodCall(MethodCall call, MethodChannel.Result result) {
        Integer id = call.argument("id");
        if (id == null) {
            result.error("pcm", "Missing playback id", null);
            return;
        }
        switch (call.method) {
            case "write":
                active = id;
                break;
            case "stop":
                if (active == id) active = 0;
                break;
            case "drain":
                break;
            default:
                result.notImplemented();
                return;
        }
        worker.execute(() -> {
            try {
                if (call.method.equals("stop")) {
                    if (owner == id) release();
                } else if (active == id) {
                    if (call.method.equals("write")) {
                        write(id, call.argument("data"));
                    } else if (owner == id) {
                        // Include the last buffered samples before handing
                        // the mic back. A stalled device has a bounded wait.
                        long limit = SystemClock.elapsedRealtime() + 3000;
                        while (active == id && track.getPlaybackHeadPosition() < frames) {
                            if (SystemClock.elapsedRealtime() > limit) {
                                throw new IllegalStateException();
                            }
                            SystemClock.sleep(5);
                        }
                        release();
                    }
                }
                result.success(null);
            } catch (RuntimeException error) {
                release();
                result.error("pcm", "Audio playback failed", null);
            }
        });
    }

    private void write(int id, byte[] data) {
        if (owner != id) {
            release();
            int min = AudioTrack.getMinBufferSize(24000,
                    AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT);
            // In a conversation Exa speaks as a call, so the phone's echo
            // canceller hears it and the microphone does not.
            VoiceAudio.INSTANCE.enterCallAudio(context);
            track = new AudioTrack.Builder()
                    .setAudioAttributes(attributes())
                    .setAudioFormat(new AudioFormat.Builder()
                            .setSampleRate(24000).setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                    .setBufferSizeInBytes(Math.max(min, 4800))
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .build();
            track.play();
            // Lines up with the session's exa-timing log: Phonon's first audio.
            android.util.Log.i("ExaPcm", "First audio for playback " + id);
            owner = id;
            takeFocus();
        }
        long limit = SystemClock.elapsedRealtime() + 2500;
        int offset = 0;
        while (active == id && offset < data.length) {
            int written = track.write(data, offset, data.length - offset,
                    AudioTrack.WRITE_NON_BLOCKING);
            if (written < 0 || SystemClock.elapsedRealtime() > limit) {
                throw new IllegalStateException();
            }
            if (written == 0) SystemClock.sleep(4);
            offset += written;
            frames += written / 2;
        }
    }

    private void release() {
        if (track == null) return;
        try {
            track.pause();
            track.flush();
        } catch (IllegalStateException ignored) {
            // Initialization may have failed.
        }
        track.release();
        track = null;
        frames = owner = 0;
        if (focus != null && audio != null) audio.abandonAudioFocusRequest(focus);
        focus = null;
    }

    private static AudioAttributes attributes() {
        return new AudioAttributes.Builder()
                .setUsage(VoiceAudio.INSTANCE.getCallAudio()
                        ? AudioAttributes.USAGE_VOICE_COMMUNICATION
                        : AudioAttributes.USAGE_ASSISTANT)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build();
    }

    /** Music and podcasts dip while Exa speaks, rather than talk over it. */
    private void takeFocus() {
        if (audio == null || focus != null) return;
        focus = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK)
                .setAudioAttributes(attributes())
                .build();
        audio.requestAudioFocus(focus);
    }

    public void close() {
        channel.setMethodCallHandler(null);
        active = 0;
        worker.execute(this::release);
        worker.shutdown();
    }
}
