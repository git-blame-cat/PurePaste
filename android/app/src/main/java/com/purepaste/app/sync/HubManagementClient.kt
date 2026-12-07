package com.purepaste.app.sync

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.decodeFromString
import org.json.JSONObject

class HubManagementClient(
    private val hub: HubClient,
    private val onDevicesFetched: (suspend (List<HubDeviceItem>) -> Unit)? = null,
) {
    suspend fun refreshCurrentDevice(name: String, appVersion: String) = withContext(Dispatchers.IO) {
        val cleanName = name.trim().take(80).ifEmpty { "Android" }
        val body = JSONObject()
            .put("protocol_version", 3)
            .put("device_name", cleanName)
            .put("platform", "android")
            .put("app_version", appVersion.take(32))
            .toString()
            .toByteArray(Charsets.UTF_8)
        hub.management("/v3/devices/current", "PUT", body).use { resp ->
            if (!resp.isSuccessful) {
                val text = runCatching { resp.body?.string().orEmpty() }.getOrDefault("")
                val headerCode = resp.header("X-PurePaste-Error").orEmpty()
                if (resp.code == 403 && (headerCode == "device_revoked" || text.contains("\"device_revoked\""))) {
                    throw ProtocolFailure("device_revoked")
                }
                if (resp.code == 409 && (headerCode == "key_epoch_mismatch" || text.contains("\"key_epoch_mismatch\""))) {
                    throw ProtocolFailure("key_epoch_mismatch")
                }
                throw ProtocolFailure(headerCode.ifBlank { "device_update_${resp.code}" })
            }
        }
    }

    suspend fun devices(overrideConfig: HubConfig? = null): HubDevicesResponse = withContext(Dispatchers.IO) {
        val parsed = hub.management("/v3/devices", "GET", overrideConfig = overrideConfig).use { resp ->
            if (!resp.isSuccessful) throw ProtocolFailure("devices_${resp.code}")
            ProtocolJson.codec.decodeFromString<HubDevicesResponse>(resp.body?.string().orEmpty())
        }
        onDevicesFetched?.invoke(parsed.devices)
        parsed
    }

    suspend fun revoke(deviceId: String) = withContext(Dispatchers.IO) {
        hub.management("/v3/devices/$deviceId", "DELETE").use {
            if (it.code != 204 && !it.isSuccessful) throw ProtocolFailure("device_revoke_${it.code}")
        }
    }

    suspend fun records(before: Long? = null, limit: Int = 30): HubRecordsResponse = withContext(Dispatchers.IO) {
        val query = if (before != null && before > 0L) "before=$before&limit=$limit" else "limit=$limit"
        hub.management("/v3/records?$query", "GET").use { resp ->
            if (!resp.isSuccessful) throw ProtocolFailure("records_${resp.code}")
            ProtocolJson.codec.decodeFromString<HubRecordsResponse>(resp.body?.string().orEmpty())
        }
    }

    suspend fun resetSpace(spaceId: String): HubSpaceResetResult = hub.resetSpace(spaceId)
}
