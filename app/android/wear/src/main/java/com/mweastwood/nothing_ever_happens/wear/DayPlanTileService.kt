package com.mweastwood.nothing_ever_happens.wear

import android.content.Context
import androidx.concurrent.futures.CallbackToFutureAdapter
import androidx.wear.protolayout.ActionBuilders
import androidx.wear.protolayout.ColorBuilders.argb
import androidx.wear.protolayout.DimensionBuilders.dp
import androidx.wear.protolayout.DimensionBuilders.expand
import androidx.wear.protolayout.LayoutElementBuilders
import androidx.wear.protolayout.ModifiersBuilders
import androidx.wear.protolayout.ResourceBuilders
import androidx.wear.protolayout.TimelineBuilders
import androidx.wear.protolayout.material.Chip
import androidx.wear.protolayout.material.ChipColors
import androidx.wear.protolayout.material.CompactChip
import androidx.wear.protolayout.material.Text
import androidx.wear.protolayout.material.Typography
import androidx.wear.protolayout.material.layouts.PrimaryLayout
import androidx.wear.tiles.RequestBuilders
import androidx.wear.tiles.TileBuilders
import androidx.wear.tiles.TileService
import com.google.common.util.concurrent.ListenableFuture
import com.google.firebase.auth.FirebaseAuth
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import java.time.LocalDate

/**
 * Swipe-left Wear OS Tile powered by ProtoLayout.
 *
 * Strictly a thin presentation + optimistic-queue shell:
 * - Zero duplicated scheduling logic on the watch.
 * - Renders directly from [WearTileCache] so it opens instantaneously offline.
 * - Refreshes stale (>15m) or day-rolled-over snapshots automatically over Watch Wi-Fi/LTE.
 * - Routes 1-tap completions and partner-help Accept/Decline actions through [WearSyncWorker].
 */
class DayPlanTileService : TileService() {

    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    override fun onDestroy() {
        serviceScope.cancel()
        super.onDestroy()
    }

    override fun onTileResourcesRequest(
        requestParams: RequestBuilders.ResourcesRequest,
    ): ListenableFuture<ResourceBuilders.Resources> {
        return CallbackToFutureAdapter.getFuture { completer ->
            completer.set(
                ResourceBuilders.Resources.Builder()
                    .setVersion(RESOURCES_VERSION)
                    .build(),
            )
            "wear-tile-resources"
        }
    }

    override fun onTileRequest(
        requestParams: RequestBuilders.TileRequest,
    ): ListenableFuture<TileBuilders.Tile> {
        return CallbackToFutureAdapter.getFuture { completer ->
            serviceScope.launch {
                try {
                    val context = applicationContext
                    val cache = WearTileCache(context)
                    val user = FirebaseAuth.getInstance().currentUser

                    val clickedId = requestParams.currentState.lastClickableId
                    var handledClick = false
                    if (user != null && clickedId.isNotBlank()) {
                        handledClick = handleTileClick(context, cache, clickedId)
                    }

                    val snapshot = if (user != null) cache.getSnapshot() else null
                    val pendingCount = if (user != null) cache.getPendingActions().size else 0

                    if (user != null) {
                        WearSyncWorker.schedulePeriodicRefresh(context)
                        val lastSyncedMs = cache.getLastSyncedEpochMs()
                        val todayIso = LocalDate.now().toString()
                        val isStale = snapshot == null ||
                            snapshot.day != todayIso ||
                            (System.currentTimeMillis() - lastSyncedMs) >= FRESHNESS_INTERVAL_MS
                        if (!handledClick && isStale) {
                            WearSyncWorker.enqueueImmediate(context)
                        }
                    }

                    val rootElement = if (user == null) {
                        buildSignedOutLayout(context, requestParams)
                    } else {
                        buildSignedInLayout(context, requestParams, snapshot, pendingCount)
                    }

                    val tile = TileBuilders.Tile.Builder()
                        .setResourcesVersion(RESOURCES_VERSION)
                        .setFreshnessIntervalMillis(FRESHNESS_INTERVAL_MS)
                        .setTileTimeline(TimelineBuilders.Timeline.fromLayoutElement(rootElement))
                        .build()

                    completer.set(tile)
                } catch (e: Exception) {
                    completer.setException(e)
                }
            }
            "wear-day-plan-tile"
        }
    }

    private suspend fun handleTileClick(
        context: Context,
        cache: WearTileCache,
        clickedId: String,
    ): Boolean {
        val nowMs = System.currentTimeMillis()
        return when {
            clickedId.startsWith(CLICK_COMPLETE_PREFIX) -> {
                val instanceId = clickedId.removePrefix(CLICK_COMPLETE_PREFIX)
                if (instanceId.isNotBlank()) {
                    cache.applyOptimisticTaskComplete(instanceId)
                    cache.enqueueAction(QueuedWearAction.completeTask(instanceId, nowMs))
                    WearSyncWorker.enqueueImmediate(context)
                    true
                } else {
                    false
                }
            }
            clickedId.startsWith(CLICK_ACCEPT_HELP_PREFIX) -> {
                val parts = clickedId.removePrefix(CLICK_ACCEPT_HELP_PREFIX).split("|", limit = 2)
                if (parts.size == 2) {
                    val (familyId, requestId) = parts
                    cache.applyOptimisticHelpHandled(requestId)
                    cache.enqueueAction(
                        QueuedWearAction.respondHelp(familyId, requestId, "accept", nowMs),
                    )
                    WearSyncWorker.enqueueImmediate(context)
                    true
                } else {
                    false
                }
            }
            clickedId.startsWith(CLICK_DECLINE_HELP_PREFIX) -> {
                val parts = clickedId.removePrefix(CLICK_DECLINE_HELP_PREFIX).split("|", limit = 2)
                if (parts.size == 2) {
                    val (familyId, requestId) = parts
                    cache.applyOptimisticHelpHandled(requestId)
                    cache.enqueueAction(
                        QueuedWearAction.respondHelp(familyId, requestId, "decline", nowMs),
                    )
                    WearSyncWorker.enqueueImmediate(context)
                    true
                } else {
                    false
                }
            }
            clickedId == CLICK_REFRESH -> {
                WearSyncWorker.enqueueImmediate(context)
                true
            }
            else -> false
        }
    }

    private fun buildSignedOutLayout(
        context: Context,
        requestParams: RequestBuilders.TileRequest,
    ): LayoutElementBuilders.LayoutElement {
        val signInClickable = launchActivityClickable(
            context = context,
            id = "open_sign_in",
            mode = WearSignInActivity.MODE_SIGN_IN,
        )
        return PrimaryLayout.Builder(requestParams.deviceConfiguration)
            .setResponsiveContentInsetEnabled(true)
            .setPrimaryLabelTextContent(
                Text.Builder(context, "Today's Plan")
                    .setTypography(Typography.TYPOGRAPHY_CAPTION1)
                    .setColor(argb(COLOR_ACCENT))
                    .build(),
            )
            .setContent(
                Text.Builder(context, "Sign in on watch for Wi-Fi & LTE sync")
                    .setTypography(Typography.TYPOGRAPHY_BODY2)
                    .setMaxLines(3)
                    .setColor(argb(COLOR_TEXT_SECONDARY))
                    .build(),
            )
            .setPrimaryChipContent(
                CompactChip.Builder(context, "Sign in", signInClickable, requestParams.deviceConfiguration)
                    .setChipColors(ChipColors(argb(COLOR_ACCENT), argb(COLOR_ON_ACCENT)))
                    .build(),
            )
            .build()
    }

    private fun buildSignedInLayout(
        context: Context,
        requestParams: RequestBuilders.TileRequest,
        snapshot: WearDayPlanSnapshot?,
        pendingSyncCount: Int,
    ): LayoutElementBuilders.LayoutElement {
        val deviceParams = requestParams.deviceConfiguration
        val headerText = snapshot?.headerSubtitle(pendingSyncCount) ?: "Syncing today's plan…"

        val columnBuilder = LayoutElementBuilders.Column.Builder()
            .setWidth(expand())
            .setHorizontalAlignment(LayoutElementBuilders.HORIZONTAL_ALIGN_CENTER)

        val incomingHelp = snapshot?.incomingHelpRequests?.firstOrNull()
        if (incomingHelp != null) {
            // Surface incoming partner help request at the top with 1-tap Accept / Can't.
            columnBuilder.addContent(
                Text.Builder(context, "${incomingHelp.requestedByName}: ${incomingHelp.taskTitle}")
                    .setTypography(Typography.TYPOGRAPHY_CAPTION1)
                    .setMaxLines(2)
                    .setColor(argb(COLOR_ALERT_TEXT))
                    .build(),
            )
            columnBuilder.addContent(LayoutElementBuilders.Spacer.Builder().setHeight(dp(4f)).build())
            columnBuilder.addContent(
                LayoutElementBuilders.Row.Builder()
                    .addContent(
                        CompactChip.Builder(
                            context,
                            "Accept",
                            loadActionClickable("$CLICK_ACCEPT_HELP_PREFIX${incomingHelp.familyId}|${incomingHelp.requestId}"),
                            deviceParams,
                        )
                            .setChipColors(ChipColors(argb(COLOR_SUCCESS), argb(COLOR_ON_ACCENT)))
                            .build(),
                    )
                    .addContent(LayoutElementBuilders.Spacer.Builder().setWidth(dp(6f)).build())
                    .addContent(
                        CompactChip.Builder(
                            context,
                            "Can't",
                            loadActionClickable("$CLICK_DECLINE_HELP_PREFIX${incomingHelp.familyId}|${incomingHelp.requestId}"),
                            deviceParams,
                        )
                            .setChipColors(ChipColors(argb(COLOR_SURFACE), argb(COLOR_TEXT_PRIMARY)))
                            .build(),
                    )
                    .build(),
            )
            columnBuilder.addContent(LayoutElementBuilders.Spacer.Builder().setHeight(dp(6f)).build())
        }

        val maxTasks = if (incomingHelp != null) 1 else 2
        val tasks = snapshot?.upNext?.take(maxTasks).orEmpty()

        if (tasks.isEmpty() && incomingHelp == null) {
            val emptyMessage = if (snapshot == null) {
                "Fetching schedule…"
            } else if (snapshot.completedTodayCount > 0) {
                "All caught up! (${snapshot.completedTodayCount} done)"
            } else {
                "No remaining tasks today"
            }
            columnBuilder.addContent(
                Text.Builder(context, emptyMessage)
                    .setTypography(Typography.TYPOGRAPHY_BODY2)
                    .setMaxLines(2)
                    .setColor(argb(COLOR_TEXT_SECONDARY))
                    .build(),
            )
        } else {
            tasks.forEachIndexed { index, task ->
                val timeLabel = WearTimeFormatter.formatMinuteOfDay(task.startMinute)
                val chip = Chip.Builder(
                    context,
                    loadActionClickable("$CLICK_COMPLETE_PREFIX${task.instanceId}"),
                    deviceParams,
                )
                    .setPrimaryLabelContent("✓ ${task.title}")
                    .setSecondaryLabelContent("$timeLabel • ${WearTimeFormatter.formatDurationCompact(task.durationMinutes)}")
                    .setChipColors(ChipColors(argb(COLOR_SURFACE), argb(COLOR_TEXT_PRIMARY)))
                    .build()
                columnBuilder.addContent(chip)
                if (index < tasks.lastIndex) {
                    columnBuilder.addContent(
                        LayoutElementBuilders.Spacer.Builder().setHeight(dp(4f)).build(),
                    )
                }
            }
        }

        // Bottom primary action: confirm-first +30m Behind (or Refresh if no snapshot yet).
        val bottomChip = if (snapshot != null) {
            CompactChip.Builder(
                context,
                "+30m Behind",
                launchActivityClickable(
                    context = context,
                    id = "open_replan",
                    mode = WearSignInActivity.MODE_REPLAN_30M,
                ),
                deviceParams,
            )
                .setChipColors(ChipColors(argb(COLOR_ACCENT), argb(COLOR_ON_ACCENT)))
                .build()
        } else {
            CompactChip.Builder(
                context,
                "Refresh",
                loadActionClickable(CLICK_REFRESH),
                deviceParams,
            )
                .setChipColors(ChipColors(argb(COLOR_SURFACE), argb(COLOR_TEXT_PRIMARY)))
                .build()
        }

        // Tapping the header opens the home menu (Ask Partner / Refresh / Sign out).
        val headerClickable = launchActivityClickable(
            context = context,
            id = "open_home",
            mode = WearSignInActivity.MODE_HOME,
        )

        return PrimaryLayout.Builder(deviceParams)
            .setResponsiveContentInsetEnabled(true)
            .setPrimaryLabelTextContent(
                Text.Builder(context, headerText)
                    .setTypography(Typography.TYPOGRAPHY_CAPTION2)
                    .setMaxLines(1)
                    .setColor(argb(COLOR_ACCENT))
                    .setModifiers(
                        ModifiersBuilders.Modifiers.Builder()
                            .setClickable(headerClickable)
                            .build(),
                    )
                    .build(),
            )
            .setContent(columnBuilder.build())
            .setPrimaryChipContent(bottomChip)
            .build()
    }

    private fun loadActionClickable(id: String): ModifiersBuilders.Clickable {
        return ModifiersBuilders.Clickable.Builder()
            .setId(id)
            .setOnClick(ActionBuilders.LoadAction.Builder().build())
            .build()
    }

    private fun launchActivityClickable(
        context: Context,
        id: String,
        mode: String,
    ): ModifiersBuilders.Clickable {
        val activity = ActionBuilders.AndroidActivity.Builder()
            .setPackageName(context.packageName)
            .setClassName(WearSignInActivity::class.java.name)
            .addKeyToExtraMapping(
                WearSignInActivity.EXTRA_MODE,
                ActionBuilders.AndroidStringExtra.Builder().setValue(mode).build(),
            )
            .build()
        return ModifiersBuilders.Clickable.Builder()
            .setId(id)
            .setOnClick(
                ActionBuilders.LaunchAction.Builder()
                    .setAndroidActivity(activity)
                    .build(),
            )
            .build()
    }

    companion object {
        private const val RESOURCES_VERSION = "1"
        private const val FRESHNESS_INTERVAL_MS = 15 * 60 * 1000L

        private const val CLICK_COMPLETE_PREFIX = "complete:"
        private const val CLICK_ACCEPT_HELP_PREFIX = "accept_help:"
        private const val CLICK_DECLINE_HELP_PREFIX = "decline_help:"
        private const val CLICK_REFRESH = "refresh"

        private const val COLOR_ACCENT = 0xFF7DD3FC.toInt()
        private const val COLOR_ON_ACCENT = 0xFF0F172A.toInt()
        private const val COLOR_SURFACE = 0xFF1F2937.toInt()
        private const val COLOR_TEXT_PRIMARY = 0xFFF8FAFC.toInt()
        private const val COLOR_TEXT_SECONDARY = 0xFFCBD5E1.toInt()
        private const val COLOR_ALERT_TEXT = 0xFFFDE68A.toInt()
        private const val COLOR_SUCCESS = 0xFF4ADE80.toInt()
    }
}
