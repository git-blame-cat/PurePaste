# 保留通过 app_process 独立启动的 Root 剪贴板与全局手势守护入口，防止 R8 裁剪或混淆 main 方法。
-keep class com.purepaste.app.root.RootClipboardMonitorDaemon { *; }
-keep class com.purepaste.app.root.RootInputMonitorDaemon { *; }
-keep class com.github.luben.zstd.** { *; }
-dontwarn android.hardware.input.InputManagerGlobal
-dontwarn android.view.InputMonitor
-dontwarn android.view.InputEventReceiver
-dontwarn android.view.InputChannel
