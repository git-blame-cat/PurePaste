package com.purepaste.app.root;

import android.hardware.input.InputManagerGlobal;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.os.Process;
import android.os.SystemClock;
import android.view.InputEvent;
import android.view.InputEventReceiver;
import android.view.InputMonitor;
import android.view.MotionEvent;
import java.io.BufferedReader;
import java.io.File;
import java.io.IOException;
import java.io.InputStreamReader;
import java.lang.reflect.Method;

/** Root-only SPY InputMonitor 入口，通过 app_process 实现底角无感上滑唤起与侧滑/上滑收起。 */
public final class RootInputMonitorDaemon {
    private static final String MONITOR_NAME = "PurePasteRootGesture";

    private RootInputMonitorDaemon() {}

    public static void main(String[] args) {
        try {
            Config config = Config.parse(args);
            Looper.prepare();
            Looper looper = Looper.myLooper();
            if (looper == null) {
                throw new IllegalStateException("input looper is unavailable");
            }

            InputMonitor inputMonitor = InputManagerGlobal.getInstance()
                .monitorGestureInput(MONITOR_NAME, config.displayId);
            GestureReceiver receiver = new GestureReceiver(inputMonitor, looper, config);
            startOwnerWatcher(looper, config.ownerPid);
            startStdinWatcher(looper, receiver);

            System.out.println("READY pid=" + Process.myPid());
            System.out.flush();
            Looper.loop();

            receiver.dispose();
            inputMonitor.dispose();
        } catch (Throwable error) {
            System.out.println(
                "ERROR " + error.getClass().getSimpleName() + ": " + error.getMessage()
            );
            error.printStackTrace(System.out);
            System.out.flush();
            System.exit(1);
        }
    }

    private static void startOwnerWatcher(Looper looper, int ownerPid) {
        Thread watcher = new Thread(() -> {
            File owner = new File("/proc/" + ownerPid);
            while (owner.exists()) {
                try {
                    Thread.sleep(30_000L);
                } catch (InterruptedException ignored) {
                    Thread.currentThread().interrupt();
                    break;
                }
            }
            looper.quitSafely();
        }, "purepaste-owner-watch");
        watcher.setDaemon(true);
        watcher.start();
    }

    private static void startStdinWatcher(Looper looper, GestureReceiver receiver) {
        Thread watcher = new Thread(() -> {
            Handler handler = new Handler(looper);
            try (BufferedReader reader = new BufferedReader(new InputStreamReader(System.in))) {
                String line;
                while ((line = reader.readLine()) != null) {
                    if (line.startsWith("PANEL ")) {
                        long sessionId = parsePanelSession(line);
                        handler.post(() -> receiver.setPanelSession(sessionId));
                    }
                }
            } catch (IOException ignored) {
                // 正常关闭通道
            }
            looper.quitSafely();
        }, "purepaste-stdin-watch");
        watcher.setDaemon(true);
        watcher.start();
    }

    private static long parsePanelSession(String line) {
        try {
            return Math.max(0L, Long.parseLong(line.substring("PANEL ".length()).trim()));
        } catch (RuntimeException ignored) {
            return 0L;
        }
    }

    private static final class GestureReceiver extends InputEventReceiver {
        private final InputMonitor inputMonitor;
        private final Config config;
        private final KeyguardProbe keyguardProbe = new KeyguardProbe();
        private static final int CANDIDATE_NONE = 0;
        private static final int CANDIDATE_WAKE = 1;
        private static final int CANDIDATE_BACK_LEFT = 2;
        private static final int CANDIDATE_BACK_RIGHT = 3;
        private static final int CANDIDATE_HOME_DISMISS = 4;
        private int candidate = CANDIDATE_NONE;
        private boolean pilfered;
        private boolean wakeTriggered;
        private long panelSessionId;
        private float startX;
        private float startY;
        private long startAt;

        GestureReceiver(InputMonitor inputMonitor, Looper looper, Config config) {
            super(inputMonitor.getInputChannel(), looper);
            this.inputMonitor = inputMonitor;
            this.config = config;
        }

        void setPanelSession(long sessionId) {
            panelSessionId = sessionId;
            candidate = CANDIDATE_NONE;
            pilfered = false;
            wakeTriggered = false;
        }

        @Override
        public void onInputEvent(InputEvent inputEvent) {
            try {
                if (inputEvent instanceof MotionEvent) {
                    handleMotionEvent((MotionEvent) inputEvent);
                }
            } finally {
                finishInputEvent(inputEvent, true);
            }
        }

        private void handleMotionEvent(MotionEvent event) {
            switch (event.getActionMasked()) {
                case MotionEvent.ACTION_DOWN:
                    startX = event.getRawX();
                    startY = event.getRawY();
                    startAt = SystemClock.uptimeMillis();
                    if (config.isInSensor(startX, startY)) {
                        // 锁屏态实时放行底角触摸（避免吞掉锁屏相机/快捷方式），且不依赖应用层解锁广播状态
                        candidate = keyguardProbe.isKeyguardLocked() ? CANDIDATE_NONE : CANDIDATE_WAKE;
                    } else if (panelSessionId > 0L && config.isInSystemGestureArea(startY)) {
                        candidate = CANDIDATE_HOME_DISMISS;
                    } else if (panelSessionId > 0L && config.isInBackEdge(startX)) {
                        candidate = startX <= config.backEdgeWidth
                            ? CANDIDATE_BACK_LEFT
                            : CANDIDATE_BACK_RIGHT;
                    } else {
                        candidate = CANDIDATE_NONE;
                    }
                    pilfered = false;
                    wakeTriggered = false;
                    break;
                case MotionEvent.ACTION_POINTER_DOWN:
                    candidate = CANDIDATE_NONE;
                    break;
                case MotionEvent.ACTION_MOVE:
                    maybePilfer(event);
                    break;
                case MotionEvent.ACTION_UP:
                    resetGesture();
                    break;
                case MotionEvent.ACTION_CANCEL:
                    if (candidate == CANDIDATE_HOME_DISMISS) {
                        emitPanelDismiss("DISMISS_HOME reason=cancel");
                    }
                    resetGesture();
                    break;
                default:
                    break;
            }
        }

        private void maybePilfer(MotionEvent event) {
            if (candidate == CANDIDATE_NONE) return;
            long duration = SystemClock.uptimeMillis() - startAt;
            if (duration > config.maxDurationMs) {
                candidate = CANDIDATE_NONE;
                return;
            }
            float signedDeltaX = event.getRawX() - startX;
            float deltaX = Math.abs(signedDeltaX);
            float absDeltaY = Math.abs(event.getRawY() - startY);

            if (candidate == CANDIDATE_HOME_DISMISS) {
                float deltaY = startY - event.getRawY();
                if (deltaY <= config.swipeThreshold || deltaY <= deltaX) return;
                candidate = CANDIDATE_NONE;
                emitPanelDismiss("DISMISS_HOME deltaY=" + deltaY);
                return;
            }
            if (candidate == CANDIDATE_BACK_LEFT || candidate == CANDIDATE_BACK_RIGHT) {
                if (pilfered) return;
                boolean inward = candidate == CANDIDATE_BACK_LEFT ? signedDeltaX > 0 : signedDeltaX < 0;
                if (!inward || deltaX <= config.backThreshold || deltaX <= absDeltaY) return;
                inputMonitor.pilferPointers();
                pilfered = true;
                emitPanelEvent("PILFERED_BACK deltaX=" + signedDeltaX, false);
                return;
            }
            float deltaY = startY - event.getRawY();
            if (wakeTriggered || deltaY <= config.swipeThreshold || deltaY <= deltaX) return;
            inputMonitor.pilferPointers();
            pilfered = true;
            wakeTriggered = true;
            System.out.println("PILFERED deltaY=" + deltaY);
            System.out.flush();
        }

        private void resetGesture() {
            candidate = CANDIDATE_NONE;
            pilfered = false;
            wakeTriggered = false;
        }

        private void emitPanelDismiss(String message) {
            emitPanelEvent(message, true);
        }

        /** 仅在明确关闭/上滑回家时清空 panelSessionId；边缘返回仅通知应用决定收起搜索/预览/面板，由 PANEL_HIDE 显式清会话。 */
        private void emitPanelEvent(String message, boolean clearSession) {
            long current = panelSessionId;
            if (clearSession) {
                panelSessionId = 0L;
            }
            System.out.println(message + " session=" + current);
            System.out.flush();
        }
        /** 直接通过 system_server WindowManager 查询当前是否锁屏，零后台轮询且不受应用冻结/广播丢弃影响。 */
        private static final class KeyguardProbe {
            private Object windowManager;
            private Method isKeyguardLockedMethod;
            private boolean initialized;

            boolean isKeyguardLocked() {
                ensureBound();
                if (windowManager == null || isKeyguardLockedMethod == null) return false;
                try {
                    Object result = isKeyguardLockedMethod.invoke(windowManager);
                    return result instanceof Boolean && (Boolean) result;
                } catch (Throwable ignored) {
                    return false;
                }
            }

            private void ensureBound() {
                if (initialized) return;
                initialized = true;
                try {
                    Class<?> sm = Class.forName("android.os.ServiceManager");
                    Object binder = sm.getMethod("getService", String.class).invoke(null, "window");
                    if (!(binder instanceof IBinder)) return;
                    Class<?> stub = Class.forName("android.view.IWindowManager$Stub");
                    Object wm = stub.getMethod("asInterface", IBinder.class).invoke(null, binder);
                    if (wm == null) return;
                    Method method = wm.getClass().getMethod("isKeyguardLocked");
                    windowManager = wm;
                    isKeyguardLockedMethod = method;
                } catch (Throwable ignored) {
                    // 查询失败时放行，由宿主 showPanel() 的 isInteractiveAndUnlocked() 兜底
                }
            }
        }
    }

    private static final class Config {
        final int ownerPid, displayId, displayWidth, displayHeight;
        final int leftSensorWidth, leftSensorHeight, rightSensorWidth, rightSensorHeight;
        final int systemGestureHeight, panelTop, backEdgeWidth;
        final float swipeThreshold, backThreshold;
        final long maxDurationMs;

        Config(
            int ownerPid, int displayId, int displayWidth, int displayHeight,
            int leftSensorWidth, int leftSensorHeight, int rightSensorWidth, int rightSensorHeight,
            int systemGestureHeight, float swipeThreshold, long maxDurationMs,
            int panelTop, int backEdgeWidth, float backThreshold
        ) {
            this.ownerPid = ownerPid;
            this.displayId = displayId;
            this.displayWidth = displayWidth;
            this.displayHeight = displayHeight;
            this.leftSensorWidth = leftSensorWidth;
            this.leftSensorHeight = leftSensorHeight;
            this.rightSensorWidth = rightSensorWidth;
            this.rightSensorHeight = rightSensorHeight;
            this.systemGestureHeight = systemGestureHeight;
            this.swipeThreshold = swipeThreshold;
            this.maxDurationMs = maxDurationMs;
            this.panelTop = panelTop;
            this.backEdgeWidth = backEdgeWidth;
            this.backThreshold = backThreshold;
        }

        boolean isInBackEdge(float x) {
            return backEdgeWidth > 0 && (x <= backEdgeWidth || x >= displayWidth - backEdgeWidth);
        }

        boolean isInSensor(float x, float y) {
            boolean inLeft = leftSensorWidth > 0 && leftSensorHeight > 0
                && x <= leftSensorWidth && y >= displayHeight - leftSensorHeight && y <= displayHeight;
            boolean inRight = rightSensorWidth > 0 && rightSensorHeight > 0
                && x >= displayWidth - rightSensorWidth && y >= displayHeight - rightSensorHeight && y <= displayHeight;
            return inLeft || inRight;
        }

        boolean isInSystemGestureArea(float y) {
            return systemGestureHeight > 0 && y >= displayHeight - systemGestureHeight && y <= displayHeight;
        }

        static Config parse(String[] args) {
            return new Config(
                intArg(args, "--owner-pid"),
                intArg(args, "--display-id"),
                intArg(args, "--display-width"),
                intArg(args, "--display-height"),
                intArg(args, "--left-sensor-width"),
                intArg(args, "--left-sensor-height"),
                intArg(args, "--right-sensor-width"),
                intArg(args, "--right-sensor-height"),
                intArg(args, "--system-gesture-height"),
                Float.parseFloat(value(args, "--swipe-threshold")),
                Long.parseLong(value(args, "--max-duration-ms")),
                intArg(args, "--panel-top"),
                intArg(args, "--back-edge-width"),
                Float.parseFloat(value(args, "--back-threshold"))
            );
        }

        private static int intArg(String[] args, String name) {
            return Integer.parseInt(value(args, name));
        }

        private static String value(String[] args, String name) {
            for (int i = 0; i < args.length - 1; i += 2) {
                if (name.equals(args[i])) return args[i + 1];
            }
            throw new IllegalArgumentException("missing argument " + name);
        }
    }
}
