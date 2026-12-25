package com.purepaste.app.root;

import android.annotation.SuppressLint;
import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.content.Context;
import android.os.Looper;
import android.os.PersistableBundle;
import android.os.Process;
import android.util.Base64;
import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStreamReader;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;

/** 以 Android system UID (1000) 运行的事件驱动后台剪贴板守护进程。 */
public final class RootClipboardMonitorDaemon {
    private static final String ORIGIN_MARKER = "com.purepaste.origin";

    private RootClipboardMonitorDaemon() {}

    public static void main(String[] args) {
        ClipboardManager manager = null;
        ClipboardManager.OnPrimaryClipChangedListener listener = null;
        try {
            Looper.prepare();
            Looper looper = Looper.myLooper();
            if (looper == null) {
                throw new IllegalStateException("clipboard looper is unavailable");
            }
            Context context = createSystemContext();
            manager = context.getSystemService(ClipboardManager.class);
            if (manager == null) {
                throw new IllegalStateException("clipboard service is unavailable");
            }

            ClipboardManager activeManager = manager;
            listener = () -> emitClipboard(activeManager, context);
            manager.addPrimaryClipChangedListener(listener);
            startStdinWatcher(looper);

            System.out.println("READY pid=" + Process.myPid());
            System.out.flush();
            emitClipboard(manager, context);
            Looper.loop();
        } catch (Throwable error) {
            System.out.println(
                "ERROR " + error.getClass().getSimpleName() + ": " + error.getMessage()
            );
            error.printStackTrace(System.out);
            System.out.flush();
            System.exit(1);
        } finally {
            if (manager != null && listener != null) {
                manager.removePrimaryClipChangedListener(listener);
            }
        }
    }

    private static Context createSystemContext() throws Exception {
        Class<?> activityThreadClass = Class.forName("android.app.ActivityThread");
        Method systemMain = activityThreadClass.getDeclaredMethod("systemMain");
        systemMain.setAccessible(true);
        Object activityThread = systemMain.invoke(null);
        Method getSystemContext = activityThreadClass.getDeclaredMethod("getSystemContext");
        getSystemContext.setAccessible(true);
        return (Context) getSystemContext.invoke(activityThread);
    }

    /** 监听父进程 stdin EOF，确保应用退出或停止守护进程时自动退出 Looper，避免残留僵尸进程。 */
    private static void startStdinWatcher(Looper looper) {
        Thread watcher = new Thread(() -> {
            try (BufferedReader reader = new BufferedReader(new InputStreamReader(System.in))) {
                while (reader.readLine() != null) {
                    // 仅监听管道关闭信号
                }
            } catch (IOException ignored) {
                // 管道关闭即正常退出信号
            }
            looper.quitSafely();
        }, "purepaste-clipboard-stdin");
        watcher.setDaemon(true);
        watcher.start();
    }

    private static void emitClipboard(ClipboardManager manager, Context context) {
        try {
            ClipDescription description = manager.getPrimaryClipDescription();
            if (description == null || isSelfWriteback(description)) {
                return;
            }
            ClipData clip = manager.getPrimaryClip();
            if (clip == null || clip.getItemCount() <= 0) {
                return;
            }
            // 包含图片/文件 URI 的剪贴板统一交由前台通道读取（避免误把 URI 或附带说明文本当纯文本抢采）
            for (int i = 0; i < clip.getItemCount(); i++) {
                if (clip.getItemAt(i).getUri() != null) {
                    return;
                }
            }
            ClipData.Item item = clip.getItemAt(0);
            String html = item.getHtmlText();
            CharSequence value = item.getText();
            if (value == null) {
                value = item.coerceToText(context);
            }
            String text = value != null ? value.toString() : "";
            String htmlText = html != null ? html : "";
            if (text.isEmpty() && htmlText.isEmpty()) {
                return;
            }
            long timestamp = description.getTimestamp();
            int sensitive = isSystemSensitive(description) ? 1 : 0;
            int isRtf = description.hasMimeType("text/rtf") ? 1 : 0;
            String sourcePackage = primaryClipSource(manager);
            String encodedSource = Base64.encodeToString(
                sourcePackage.getBytes(StandardCharsets.UTF_8),
                Base64.NO_WRAP
            );
            String encodedHtml = Base64.encodeToString(
                htmlText.getBytes(StandardCharsets.UTF_8),
                Base64.NO_WRAP
            );
            String encodedText = Base64.encodeToString(
                text.getBytes(StandardCharsets.UTF_8),
                Base64.NO_WRAP
            );
            System.out.println(
                "CLIPBOARD " + timestamp + " " + sensitive + " " + isRtf + " "
                    + encodedSource + " " + encodedHtml + " " + encodedText
            );
            System.out.flush();
        } catch (Throwable error) {
            System.out.println(
                "CAPTURE_ERROR " + error.getClass().getSimpleName() + ": " + error.getMessage()
            );
            System.out.flush();
        }
    }

    @SuppressLint("BlockedPrivateApi")
    private static String primaryClipSource(ClipboardManager manager) {
        try {
            Method method = ClipboardManager.class.getDeclaredMethod("getPrimaryClipSource");
            method.setAccessible(true);
            Object source = method.invoke(manager);
            return source instanceof String ? (String) source : "";
        } catch (Throwable ignored) {
            return "";
        }
    }

    private static boolean isSelfWriteback(ClipDescription description) {
        PersistableBundle extras = description.getExtras();
        return extras != null && extras.getString(ORIGIN_MARKER) != null;
    }

    private static boolean isSystemSensitive(ClipDescription description) {
        PersistableBundle extras = description.getExtras();
        return extras != null && extras.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE, false);
    }
}
