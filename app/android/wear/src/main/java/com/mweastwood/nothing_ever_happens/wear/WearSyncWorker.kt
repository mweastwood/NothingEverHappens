package com.mweastwood.nothing_ever_happens.wear

import android.content.Context
import androidx.wear.tiles.TileService
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import com.google.firebase.auth.FirebaseAuth
import org.json.JSONObject
import java.time.LocalDate
import java.util.concurrent.TimeUnit

/**
 * Background worker that drains offline watch actions and refreshes the cached
 * [WearDayPlanSnapshot] over Watch Wi-Fi/LTE, then triggers a Wear OS Tile redraw.
 */
class WearSyncWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    override suspend fun doWork(): Result {
        val auth = FirebaseAuth.getInstance()
        if (auth.currentUser == null) {
            TileService.getUpdater(applicationContext)
                .requestUpdate(DayPlanTileService::class.java)
            return Result.success()
        }

        val cache = WearTileCache(applicationContext)
        val client = WearBackendClient(auth)

        var latestSnapshot: WearDayPlanSnapshot? = null
        var encounteredTransientFailure = false
        val todayIso = LocalDate.now().toString()

        // 1. Drain offline queued actions in FIFO order.
        val pending = cache.getPendingActions()
        for (action in pending) {
            val payload = try {
                JSONObject(action.payloadJson)
            } catch (_: Exception) {
                cache.removeAction(action.id)
                continue
            }

            val response: WearApiResponse = when (action.type) {
                QueuedWearAction.TYPE_COMPLETE_TASK -> {
                    val instanceId = payload.optString("instanceId", "")
                    if (instanceId.isBlank()) {
                        cache.removeAction(action.id)
                        continue
                    }
                    val (res, snap) = client.completeTask(instanceId)
                    if (snap != null) latestSnapshot = snap
                    res
                }
                QueuedWearAction.TYPE_RESPOND_HELP -> {
                    val familyId = payload.optString("familyId", "")
                    val requestId = payload.optString("requestId", "")
                    val helpAction = payload.optString("action", "")
                    if (familyId.isBlank() || requestId.isBlank() || helpAction.isBlank()) {
                        cache.removeAction(action.id)
                        continue
                    }
                    client.respondPartnerHelp(familyId, requestId, helpAction)
                }
                QueuedWearAction.TYPE_REPLAN_APPLY -> {
                    // Never apply a confirmed replan from a prior civil day.
                    if (QueuedWearAction.isConfirmedReplanStale(payload, todayIso)) {
                        cache.removeAction(action.id)
                        continue
                    }
                    val day = payload.optString("day", "")
                    val delay = payload.optInt("delayMinutes", 30)
                    val nowMinute = if (payload.has("nowMinuteOfDay")) {
                        payload.optInt("nowMinuteOfDay")
                    } else {
                        null
                    }
                    val selectedIds = mutableListOf<String>()
                    val selectedArr = payload.optJSONArray("selectedChangeIds")
                    if (selectedArr != null) {
                        for (i in 0 until selectedArr.length()) {
                            val id = selectedArr.optString(i, "")
                            if (id.isNotBlank()) selectedIds.add(id)
                        }
                    }
                    if (selectedIds.isEmpty()) {
                        cache.removeAction(action.id)
                        continue
                    }
                    val (res, snap) = client.applyReplan(
                        delayMinutes = delay,
                        day = day,
                        nowMinuteOfDay = nowMinute,
                        selectedChangeIds = selectedIds,
                    )
                    if (snap != null) latestSnapshot = snap
                    res
                }
                QueuedWearAction.TYPE_REQUEST_HELP -> {
                    client.requestPartnerHelp(payload)
                }
                else -> {
                    cache.removeAction(action.id)
                    continue
                }
            }

            when {
                response.isSuccess -> cache.removeAction(action.id)
                response.isPermanentClientError -> {
                    // Drop permanent 4xx (e.g. already accepted/completed/404) so queue never deadlocks.
                    cache.removeAction(action.id)
                }
                else -> {
                    // Preserve action for retry on transient network/5xx/401 error.
                    encounteredTransientFailure = true
                    break
                }
            }
        }

        // 2. Refresh authoritative /dayPlan snapshot from backend.
        if (!encounteredTransientFailure) {
            val (planRes, freshSnapshot) = client.fetchDayPlan()
            if (planRes.isSuccess && freshSnapshot != null) {
                latestSnapshot = freshSnapshot
            } else if (!planRes.isPermanentClientError) {
                encounteredTransientFailure = true
            }
        }

        // 3. Reconcile with any optimistic Tile taps queued during the network call.
        if (latestSnapshot != null) {
            cache.saveSnapshotPreservingPendingOptimistic(latestSnapshot)
        }

        TileService.getUpdater(applicationContext)
            .requestUpdate(DayPlanTileService::class.java)

        return if (encounteredTransientFailure) Result.retry() else Result.success()
    }

    companion object {
        private const val UNIQUE_SYNC_WORK = "neh_wear_sync_now"
        private const val UNIQUE_PERIODIC_WORK = "neh_wear_sync_periodic"

        fun enqueueImmediate(context: Context) {
            val constraints = Constraints.Builder()
                .setRequiredNetworkType(NetworkType.CONNECTED)
                .build()
            val request = OneTimeWorkRequestBuilder<WearSyncWorker>()
                .setConstraints(constraints)
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
                .build()
            // APPEND_OR_REPLACE avoids canceling an in-flight HTTP sync mid-mutation.
            WorkManager.getInstance(context)
                .enqueueUniqueWork(UNIQUE_SYNC_WORK, ExistingWorkPolicy.APPEND_OR_REPLACE, request)
        }

        fun schedulePeriodicRefresh(context: Context) {
            val constraints = Constraints.Builder()
                .setRequiredNetworkType(NetworkType.CONNECTED)
                .build()
            val request = PeriodicWorkRequestBuilder<WearSyncWorker>(15, TimeUnit.MINUTES)
                .setConstraints(constraints)
                .build()
            WorkManager.getInstance(context)
                .enqueueUniquePeriodicWork(
                    UNIQUE_PERIODIC_WORK,
                    ExistingPeriodicWorkPolicy.KEEP,
                    request,
                )
        }

        fun cancelAll(context: Context) {
            val wm = WorkManager.getInstance(context)
            wm.cancelUniqueWork(UNIQUE_SYNC_WORK)
            wm.cancelUniqueWork(UNIQUE_PERIODIC_WORK)
        }
    }
}
