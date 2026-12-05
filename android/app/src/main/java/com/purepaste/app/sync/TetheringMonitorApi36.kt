package com.purepaste.app.sync

import android.content.Context
import android.net.TetheringInterface
import android.net.TetheringManager
import androidx.annotation.DoNotInline
import androidx.annotation.RequiresApi

@RequiresApi(36)
internal object TetheringMonitorApi36 {
    @DoNotInline fun register(context: Context, onChanged: (Set<String>) -> Unit): Any {
        val manager = requireNotNull(context.getSystemService(TetheringManager::class.java))
        val callback = object : TetheringManager.TetheringEventCallback {
            override fun onTetheredInterfacesChanged(interfaces: MutableSet<TetheringInterface>) {
                onChanged(interfaces.filter { it.getType() == TetheringManager.TETHERING_WIFI }.map { it.getInterface() }.filter(String::isNotBlank).toSet())
            }
        }
        manager.registerTetheringEventCallback(context.mainExecutor, callback)
        return callback
    }

    @DoNotInline fun unregister(context: Context, callback: Any) {
        val manager = requireNotNull(context.getSystemService(TetheringManager::class.java))
        manager.unregisterTetheringEventCallback(callback as TetheringManager.TetheringEventCallback)
    }
}
