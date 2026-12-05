package com.purepaste.app.service

import android.accessibilityservice.AccessibilityService
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

/** 仅响应用户从 PurePaste 卡片触发的粘贴，不监听或保存其它应用的文本内容。 */
class PurePasteAccessibilityService : AccessibilityService() {
    companion object {
        @Volatile private var active: PurePasteAccessibilityService? = null

        fun pasteIntoFocusedField(): Boolean {
            val service = active ?: return false
            val root = service.rootInActiveWindow ?: return false
            val target = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
                ?: root.findAccessibilityNodeInfosByViewId("android:id/content").firstOrNull { it.isEditable }
            return target?.performAction(AccessibilityNodeInfo.ACTION_PASTE) == true
        }

        fun isConnected(): Boolean = active != null
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        active = this
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) = Unit
    override fun onInterrupt() = Unit

    override fun onDestroy() {
        if (active === this) active = null
        super.onDestroy()
    }
}
