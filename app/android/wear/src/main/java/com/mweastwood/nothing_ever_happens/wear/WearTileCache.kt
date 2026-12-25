package com.mweastwood.nothing_ever_happens.wear

import android.content.Context
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.longPreferencesKey
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import kotlinx.coroutines.flow.first
import java.util.UUID

private val Context.wearTileDataStore by preferencesDataStore(name = "neh_wear_tile_cache")

/**
 * Local DataStore cache for the standalone Wear OS Tile:
 * - Stores the last synced [WearDayPlanSnapshot] JSON so the Tile renders instantly offline.
 * - Stores FIFO pending [QueuedWearAction] items drained by [WearSyncWorker].
 * - Atomically persists a stable watch device ID for `users/{uid}/devices/{deviceId}`.
 */
class WearTileCache(private val context: Context) {

    companion object {
        private val KEY_SNAPSHOT_JSON = stringPreferencesKey("day_plan_snapshot_json")
        private val KEY_PENDING_ACTIONS_JSON = stringPreferencesKey("pending_actions_json")
        private val KEY_LAST_SYNCED_MS = longPreferencesKey("last_synced_epoch_ms")
        private val KEY_DEVICE_ID = stringPreferencesKey("watch_device_id")
    }

    suspend fun getSnapshot(): WearDayPlanSnapshot? {
        val prefs = context.wearTileDataStore.data.first()
        val raw = prefs[KEY_SNAPSHOT_JSON] ?: return null
        return WearDayPlanSnapshot.fromJsonString(raw)
    }

    suspend fun getLastSyncedEpochMs(): Long {
        return context.wearTileDataStore.data.first()[KEY_LAST_SYNCED_MS] ?: 0L
    }

    suspend fun saveSnapshot(
        snapshot: WearDayPlanSnapshot,
        syncedAtMs: Long = System.currentTimeMillis(),
    ) {
        context.wearTileDataStore.edit { prefs ->
            prefs[KEY_SNAPSHOT_JSON] = snapshot.toJson().toString()
            prefs[KEY_LAST_SYNCED_MS] = syncedAtMs
        }
    }

    /**
     * Atomically saves a server-fetched [snapshot] while re-applying any still-pending
     * optimistic actions tapped during the network round-trip so the Tile never flickers.
     */
    suspend fun saveSnapshotPreservingPendingOptimistic(
        snapshot: WearDayPlanSnapshot,
        syncedAtMs: Long = System.currentTimeMillis(),
    ) {
        context.wearTileDataStore.edit { prefs ->
            val pending = QueuedWearAction.parseQueue(prefs[KEY_PENDING_ACTIONS_JSON] ?: "")
            val reconciled = snapshot.applyPendingOptimisticActions(pending)
            prefs[KEY_SNAPSHOT_JSON] = reconciled.toJson().toString()
            prefs[KEY_LAST_SYNCED_MS] = syncedAtMs
        }
    }

    suspend fun getPendingActions(): List<QueuedWearAction> {
        val prefs = context.wearTileDataStore.data.first()
        val raw = prefs[KEY_PENDING_ACTIONS_JSON] ?: return emptyList()
        return QueuedWearAction.parseQueue(raw)
    }

    suspend fun enqueueAction(action: QueuedWearAction) {
        context.wearTileDataStore.edit { prefs ->
            val current = QueuedWearAction.parseQueue(prefs[KEY_PENDING_ACTIONS_JSON] ?: "")
            val updated = QueuedWearAction.enqueueDeduplicated(current, action)
            prefs[KEY_PENDING_ACTIONS_JSON] = QueuedWearAction.encodeQueue(updated)
        }
    }

    suspend fun removeAction(actionId: String) {
        context.wearTileDataStore.edit { prefs ->
            val current = QueuedWearAction.parseQueue(prefs[KEY_PENDING_ACTIONS_JSON] ?: "")
            val updated = current.filterNot { it.id == actionId }
            prefs[KEY_PENDING_ACTIONS_JSON] = QueuedWearAction.encodeQueue(updated)
        }
    }

    suspend fun applyOptimisticTaskComplete(instanceId: String) {
        context.wearTileDataStore.edit { prefs ->
            val current = WearDayPlanSnapshot.fromJsonString(prefs[KEY_SNAPSHOT_JSON] ?: "") ?: return@edit
            val updated = current.withOptimisticTaskCompleted(instanceId)
            prefs[KEY_SNAPSHOT_JSON] = updated.toJson().toString()
        }
    }

    suspend fun applyOptimisticHelpHandled(requestId: String) {
        context.wearTileDataStore.edit { prefs ->
            val current = WearDayPlanSnapshot.fromJsonString(prefs[KEY_SNAPSHOT_JSON] ?: "") ?: return@edit
            val updated = current.withOptimisticHelpHandled(requestId)
            prefs[KEY_SNAPSHOT_JSON] = updated.toJson().toString()
        }
    }

    /** Atomically reads or initializes the watch's stable device ID inside a single DataStore edit. */
    suspend fun getOrCreateDeviceId(): String {
        var resolved = ""
        context.wearTileDataStore.edit { prefs ->
            val existing = prefs[KEY_DEVICE_ID]
            if (!existing.isNullOrBlank()) {
                resolved = existing
            } else {
                val created = "wear-${UUID.randomUUID()}"
                prefs[KEY_DEVICE_ID] = created
                resolved = created
            }
        }
        return resolved
    }

    suspend fun getExistingDeviceId(): String? {
        return context.wearTileDataStore.data.first()[KEY_DEVICE_ID]?.takeIf { it.isNotBlank() }
    }

    suspend fun clearSessionCache() {
        context.wearTileDataStore.edit { prefs ->
            prefs.remove(KEY_SNAPSHOT_JSON)
            prefs.remove(KEY_PENDING_ACTIONS_JSON)
            prefs.remove(KEY_LAST_SYNCED_MS)
        }
    }
}
