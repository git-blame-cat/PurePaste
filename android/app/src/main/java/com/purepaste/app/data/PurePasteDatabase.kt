package com.purepaste.app.data

import android.content.Context
import androidx.room.*
import kotlinx.coroutines.flow.Flow

@Entity(tableName = "clipboard_items")
data class ClipboardItemEntity(
    @PrimaryKey val id: String,
    @ColumnInfo(name = "sync_key") val syncKey: String,
    val kind: String,
    @ColumnInfo(name = "sub_kind") val subKind: String? = null,
    @ColumnInfo(name = "group_id") val groupId: String? = null,
    @ColumnInfo(name = "source_app_id") val sourceAppId: String? = null,
    @ColumnInfo(name = "source_app_name") val sourceAppName: String? = null,
    @ColumnInfo(name = "accent_start") val accentStart: String = "#2563EB",
    @ColumnInfo(name = "accent_end") val accentEnd: String = "#3B82F6",
    @ColumnInfo(name = "content_device_id") val contentDeviceId: String,
    @ColumnInfo(name = "content_device_name") val contentDeviceName: String,
    @ColumnInfo(name = "updated_by_device_id") val updatedByDeviceId: String,
    val content: String,
    @ColumnInfo(name = "content_hash") val contentHash: String,
    @ColumnInfo(name = "perceptual_hash") val perceptualHash: String? = null,
    val summary: String,
    @ColumnInfo(name = "text_char_count") val textCharCount: Int = 0,
    @ColumnInfo(name = "size_bytes") val sizeBytes: Long = 0,
    @ColumnInfo(name = "use_count") val useCount: Int = 0,
    @ColumnInfo(name = "is_favorite") val isFavorite: Boolean = false,
    @ColumnInfo(name = "is_pinned") val isPinned: Boolean = false,
    @ColumnInfo(name = "is_sensitive") val isSensitive: Boolean = false,
    val note: String? = null,
    @ColumnInfo(name = "blob_id") val blobId: String? = null,
    @ColumnInfo(name = "lan_acked") val lanAcked: Boolean = false,
    @ColumnInfo(name = "hub_acked_seq") val hubAckedSeq: Long? = null,
    val platform: String = "android",
    @ColumnInfo(name = "created_at") val createdAt: Long,
    @ColumnInfo(name = "updated_at") val updatedAt: Long,
    @ColumnInfo(name = "meta_updated_at") val metaUpdatedAt: Long,
    @ColumnInfo(name = "deleted_at") val deletedAt: Long? = null,
)

@Dao
interface ClipboardDao {
    @Query("SELECT * FROM clipboard_items WHERE deleted_at IS NULL ORDER BY is_pinned DESC, updated_at DESC LIMIT 100")
    fun observeAll(): Flow<List<ClipboardItemEntity>>

    @Query("SELECT * FROM clipboard_items WHERE deleted_at IS NULL AND (summary LIKE '%' || :kw || '%' OR note LIKE '%' || :kw || '%') ORDER BY is_pinned DESC, updated_at DESC LIMIT 100")
    fun search(kw: String): Flow<List<ClipboardItemEntity>>

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsert(item: ClipboardItemEntity)

    @Query("UPDATE clipboard_items SET is_favorite = NOT is_favorite, updated_by_device_id = :deviceId, meta_updated_at = :now WHERE id = :id")
    suspend fun toggleFavorite(id: String, deviceId: String, now: Long)

    @Query("UPDATE clipboard_items SET is_pinned = NOT is_pinned, updated_by_device_id = :deviceId, meta_updated_at = :now WHERE id = :id")
    suspend fun togglePinned(id: String, deviceId: String, now: Long)

    @Query("UPDATE clipboard_items SET deleted_at = :now, updated_by_device_id = :deviceId, meta_updated_at = :now WHERE id = :id")
    suspend fun softDelete(id: String, deviceId: String, now: Long)
}

@Database(entities = [ClipboardItemEntity::class], version = 1, exportSchema = false)
abstract class PurePasteDatabase : RoomDatabase() {
    abstract fun clipboardDao(): ClipboardDao

    companion object {
        @Volatile private var instance: PurePasteDatabase? = null

        fun get(context: Context): PurePasteDatabase =
            instance ?: synchronized(this) {
                instance ?: Room.databaseBuilder(
                    context.applicationContext,
                    PurePasteDatabase::class.java,
                    "purepaste.db"
                ).build().also { instance = it }
            }
    }
}
