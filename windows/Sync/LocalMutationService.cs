using PurePaste.Storage;

namespace PurePaste.Sync;

/// <summary>Protocol Suite v3 本地变更入口：直接驱动 SyncStore 7 字段 CRDT + 零合成 Outbox 封包。</summary>
public sealed class LocalMutationService
{
    private readonly SyncStore _store;
    private readonly Action _wake;
    private readonly Func<bool> _allowSensitiveSync;

    public LocalMutationService(SyncStore store, Action wake, Func<bool>? allowSensitiveSync = null)
    {
        _store = store;
        _wake = wake;
        _allowSensitiveSync = allowSensitiveSync ?? (() => false);
    }

    public async Task<bool> UpdateMetadataAsync(
        string idOrSyncKey, IReadOnlyDictionary<string, object?> changes, CancellationToken ct = default)
    {
        var updated = await _store.MutateMetadataAsync(idOrSyncKey, changes, _allowSensitiveSync(), ct);
        if (updated) _wake();
        return updated;
    }

    public async Task<bool> DeleteAsync(
        string idOrSyncKey,
        bool deleteFavorites,
        bool onlyFavoriteScope,
        bool currentFavoriteScope,
        CancellationToken ct = default)
    {
        var deleted = await _store.DeleteItemAsync(
            idOrSyncKey, deleteFavorites, onlyFavoriteScope, currentFavoriteScope, ct);
        if (deleted) _wake();
        return deleted;
    }

    public async Task UpsertGroupAsync(GroupUpsertInput group, CancellationToken ct = default)
    {
        await _store.UpsertGroupAsync(group, ct);
        _wake();
    }

    public async Task<bool> DeleteGroupAsync(string groupId, CancellationToken ct = default)
    {
        var deleted = await _store.DeleteGroupAsync(groupId, ct);
        if (deleted) _wake();
        return deleted;
    }

    /// <summary>记录卡片重用；开启“复制/粘贴后置顶刷新时间”时推进 content 版本并唤醒同步。</summary>
    public async Task<bool> RecordReuseAsync(string id, bool refreshUpdatedAt, CancellationToken ct = default)
    {
        var synced = await _store.RecordReuseAsync(id, refreshUpdatedAt, ct);
        if (synced) _wake();
        return synced;
    }
}
