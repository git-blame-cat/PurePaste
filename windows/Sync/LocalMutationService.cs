using System.Text.Json;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed class LocalMutationService
{
    private readonly PurePasteDatabase _database;private readonly SyncStore _store;private readonly DpapiSecretVault _vault;private readonly LocalIdentity _identity;private readonly Func<bool> _hubConfigured;private readonly Action _wake;private readonly Func<bool> _syncSensitive;
    public LocalMutationService(PurePasteDatabase database,SyncStore store,DpapiSecretVault vault,LocalIdentity identity,Func<bool> hubConfigured,Action wake,Func<bool> syncSensitive){_database=database;_store=store;_vault=vault;_identity=identity;_hubConfigured=hubConfigured;_wake=wake;_syncSensitive=syncSensitive;}

    public async Task<bool> UpdateMetadataAsync(string syncKey,IReadOnlyDictionary<string,object?> changes,CancellationToken ct=default)
    {
        var state=await _database.GetSyncStateAsync(ct);var key=RequireKey(state);var targets=await TargetsAsync(ct);var json=changes.ToDictionary(x=>x.Key,x=>JsonSerializer.SerializeToElement(x.Value));var result=await _database.UpdateMetadataAsync(syncKey,_identity.DeviceId,changes,_syncSensitive(),(revision,seq,now)=>EventEnvelopeFactory.Create(new UpdateMetaPayload(_identity.DeviceId,now,json),"update_meta",syncKey,revision,now,state,_identity.DeviceId,seq,key,targets),ct);if(result)_wake();return result;
    }

    public async Task<bool> DeleteAsync(string syncKey,bool deleteFavorites,bool onlyFavoriteScope,bool currentFavoriteScope,CancellationToken ct=default)
    {
        var state=await _database.GetSyncStateAsync(ct);var key=RequireKey(state);var targets=await TargetsAsync(ct);var result=await _database.SoftDeleteAsync(syncKey,_identity.DeviceId,deleteFavorites,onlyFavoriteScope,currentFavoriteScope,(revision,seq,now)=>EventEnvelopeFactory.Create(new DeleteItemPayload(_identity.DeviceId,now,now),"delete_item",syncKey,revision,now,state,_identity.DeviceId,seq,key,targets),ct);if(result)_wake();return result;
    }

    public async Task UpsertGroupAsync(GroupPayload group,CancellationToken ct=default)
    {
        var state=await _database.GetSyncStateAsync(ct);var key=RequireKey(state);var targets=await TargetsAsync(ct);var revision=Uuid7.NewString();await _database.UpsertGroupAsync(group,(seq,now)=>EventEnvelopeFactory.Create(new UpsertGroupPayload(group),"upsert_group",group.Id,revision,now,state,_identity.DeviceId,seq,key,targets),ct);_wake();
    }

    public async Task<bool> DeleteGroupAsync(string groupId,CancellationToken ct=default)
    {
        var state=await _database.GetSyncStateAsync(ct);var key=RequireKey(state);var targets=await TargetsAsync(ct);var result=await _database.DeleteGroupAsync(groupId,_identity.DeviceId,(seq,revision,now)=>EventEnvelopeFactory.Create(new DeleteGroupPayload(_identity.DeviceId,now,now),"delete_group",groupId,revision,now,state,_identity.DeviceId,seq,key,targets),ct);if(result)_wake();return result;
    }

    private byte[] RequireKey(SyncState state)=>_vault.TryGet(state.SpaceId,state.KeyEpoch,"enc_key")??throw new InvalidOperationException("missing_epoch_key");
    private async Task<IReadOnlyList<string>> TargetsAsync(CancellationToken ct){var peers=await _store.GetPeerRoutesAsync(ct);var targets=peers.Select(p=>"peer:"+p.DeviceId).ToList();if(_hubConfigured())targets.Add("hub");return targets;}
}
