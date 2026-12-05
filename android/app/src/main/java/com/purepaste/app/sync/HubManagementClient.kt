package com.purepaste.app.sync

import org.json.JSONObject

class HubManagementClient(private val hub: HubClient) {
    suspend fun refreshCurrentDevice(name: String, appVersion: String) {
        require(name.trim().codePointCount(0, name.trim().length) in 1..80 && appVersion.length in 1..32)
        val body = JSONObject().put("protocol_version", 2).put("device_name", name.trim()).put("platform", "android").put("app_version", appVersion).toString().toByteArray()
        hub.management("/v2/devices/current", "PUT", body).use { if (!it.isSuccessful) throw ProtocolFailure("device_update_${it.code}") }
    }
    suspend fun devices(): String = hub.management("/v2/devices", "GET").use { if (!it.isSuccessful) throw ProtocolFailure("devices_${it.code}"); it.body?.string().orEmpty() }
    suspend fun revoke(deviceId: String) { hub.management("/v2/devices/$deviceId", "DELETE").use { if (it.code != 204) throw ProtocolFailure("device_revoke_${it.code}") } }
    suspend fun records(before: Long, limit: Int = 30): String = hub.management("/v2/events/records?before=$before&limit=$limit", "GET").use { if (!it.isSuccessful) throw ProtocolFailure("records_${it.code}"); it.body?.string().orEmpty() }
    suspend fun deleteRecord(seq: Long) { hub.management("/v2/events/$seq", "DELETE").use { if (!it.isSuccessful) throw ProtocolFailure("record_delete_${it.code}") } }
    suspend fun clear(throughSeq: Long, spaceId: String, deleteBlobs: Boolean) {
        val body = JSONObject().put("protocol_version", 2).put("through_seq", throughSeq).put("confirm_space_id", spaceId).put("delete_blobs", deleteBlobs).toString().toByteArray()
        hub.management("/v2/events/clear", "POST", body).use { if (!it.isSuccessful) throw ProtocolFailure("records_clear_${it.code}") }
    }
}
