package com.mweastwood.nothing_ever_happens.wear

import org.json.JSONArray
import org.json.JSONObject

/**
 * Pure Kotlin mirror of `core/` [DayPlanTileTask] JSON schema.
 * No scheduling logic lives on the watch; this is strictly a presentation + cache model.
 */
data class WearTileTask(
    val instanceId: String,
    val scheduleId: String,
    val title: String,
    val startMinute: Int,
    val endMinute: Int,
    val isPinned: Boolean = false,
    val isFamily: Boolean = false,
    val priority: String = "medium",
    val overbookPolicy: String = "punt",
) {
    val durationMinutes: Int
        get() = (endMinute - startMinute).coerceIn(0, 1440)

    fun toJson(): JSONObject = JSONObject().apply {
        put("instanceId", instanceId)
        put("scheduleId", scheduleId)
        put("title", title)
        put("startMinute", startMinute)
        put("endMinute", endMinute)
        put("isPinned", isPinned)
        put("isFamily", isFamily)
        put("priority", priority)
        put("overbookPolicy", overbookPolicy)
    }

    companion object {
        fun fromJson(json: JSONObject): WearTileTask = WearTileTask(
            instanceId = json.optString("instanceId", ""),
            scheduleId = json.optString("scheduleId", ""),
            title = json.optString("title", ""),
            startMinute = json.optInt("startMinute", 0),
            endMinute = json.optInt("endMinute", 0),
            isPinned = json.optBoolean("isPinned", false),
            isFamily = json.optBoolean("isFamily", false),
            priority = json.optString("priority", "medium"),
            overbookPolicy = json.optString("overbookPolicy", "punt"),
        )
    }
}

data class WearTileHelpRequest(
    val requestId: String,
    val familyId: String,
    val taskTitle: String,
    val requestedByName: String,
    val note: String? = null,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("requestId", requestId)
        put("familyId", familyId)
        put("taskTitle", taskTitle)
        put("requestedByName", requestedByName)
        if (!note.isNullOrBlank()) put("note", note)
    }

    companion object {
        fun fromJson(json: JSONObject): WearTileHelpRequest {
            val rawNote = json.optString("note", "").trim()
            return WearTileHelpRequest(
                requestId = json.optString("requestId", ""),
                familyId = json.optString("familyId", ""),
                taskTitle = json.optString("taskTitle", ""),
                requestedByName = json.optString("requestedByName", ""),
                note = rawNote.ifEmpty { null },
            )
        }
    }
}

data class WearTileProposalSummary(
    val shiftCount: Int = 0,
    val puntCount: Int = 0,
    val skipCount: Int = 0,
    val funBorrowCount: Int = 0,
    val conflictCount: Int = 0,
) {
    val hasMajorChanges: Boolean
        get() = puntCount > 0 || skipCount > 0 || funBorrowCount > 0 || conflictCount > 0

    fun toJson(): JSONObject = JSONObject().apply {
        put("shiftCount", shiftCount)
        put("puntCount", puntCount)
        put("skipCount", skipCount)
        put("funBorrowCount", funBorrowCount)
        put("conflictCount", conflictCount)
    }

    companion object {
        fun fromJson(json: JSONObject?): WearTileProposalSummary {
            if (json == null) return WearTileProposalSummary()
            return WearTileProposalSummary(
                shiftCount = json.optInt("shiftCount", 0),
                puntCount = json.optInt("puntCount", 0),
                skipCount = json.optInt("skipCount", 0),
                funBorrowCount = json.optInt("funBorrowCount", 0),
                conflictCount = json.optInt("conflictCount", 0),
            )
        }
    }
}

/**
 * Pure Kotlin mirror of `core/` [DayPlanTileSnapshot] JSON schema.
 */
data class WearDayPlanSnapshot(
    val day: String,
    val generatedAt: String,
    val timezoneOffsetMinutes: Int = 0,
    val totalOpenMinutes: Int = 0,
    val usableOpenMinutes: Int = 0,
    val plannedMinutes: Int = 0,
    val remainingPendingCount: Int = 0,
    val completedTodayCount: Int = 0,
    val activeBlockLabel: String? = null,
    val activeBlockCategory: String? = null,
    val nextOpenMinute: Int? = null,
    val upNext: List<WearTileTask> = emptyList(),
    val incomingHelpRequests: List<WearTileHelpRequest> = emptyList(),
    val pendingProposal: WearTileProposalSummary = WearTileProposalSummary(),
    val familyId: String? = null,
    val defaultPartnerUserId: String? = null,
    val defaultPartnerName: String? = null,
) {
    fun withOptimisticTaskCompleted(instanceId: String): WearDayPlanSnapshot {
        val removed = upNext.firstOrNull { it.instanceId == instanceId } ?: return this
        val nextUpNext = upNext.filterNot { it.instanceId == instanceId }
        val nextRemaining = (remainingPendingCount - 1).coerceAtLeast(nextUpNext.size)
        val nextPlanned = (plannedMinutes - removed.durationMinutes).coerceAtLeast(0)
        return copy(
            upNext = nextUpNext,
            remainingPendingCount = nextRemaining,
            completedTodayCount = completedTodayCount + 1,
            plannedMinutes = nextPlanned,
        )
    }

    fun withOptimisticHelpHandled(requestId: String): WearDayPlanSnapshot {
        val nextHelp = incomingHelpRequests.filterNot { it.requestId == requestId }
        if (nextHelp.size == incomingHelpRequests.size) return this
        return copy(incomingHelpRequests = nextHelp)
    }

    /**
     * Re-applies still-pending optimistic completions & partner-help responses
     * onto a freshly fetched server snapshot so concurrent Tile taps never flicker back.
     */
    fun applyPendingOptimisticActions(actions: List<QueuedWearAction>): WearDayPlanSnapshot {
        var result = this
        for (action in actions) {
            val payload = try {
                JSONObject(action.payloadJson)
            } catch (_: Exception) {
                continue
            }
            when (action.type) {
                QueuedWearAction.TYPE_COMPLETE_TASK -> {
                    val instanceId = payload.optString("instanceId", "")
                    if (instanceId.isNotBlank()) {
                        result = result.withOptimisticTaskCompleted(instanceId)
                    }
                }
                QueuedWearAction.TYPE_RESPOND_HELP -> {
                    val requestId = payload.optString("requestId", "")
                    if (requestId.isNotBlank()) {
                        result = result.withOptimisticHelpHandled(requestId)
                    }
                }
            }
        }
        return result
    }

    fun headerSubtitle(pendingSyncCount: Int = 0): String {
        val syncSuffix = if (pendingSyncCount > 0) " • Syncing" else ""
        if (!activeBlockLabel.isNullOrBlank()) {
            val openText = nextOpenMinute?.let { " • Free ${WearTimeFormatter.formatMinuteOfDay(it)}" } ?: ""
            return "$activeBlockLabel$openText$syncSuffix"
        }
        val plannedStr = WearTimeFormatter.formatDurationCompact(plannedMinutes)
        val usableStr = WearTimeFormatter.formatDurationCompact(usableOpenMinutes)
        return "$plannedStr / $usableStr • $completedTodayCount done$syncSuffix"
    }

    fun toJson(): JSONObject = JSONObject().apply {
        put("day", day)
        put("generatedAt", generatedAt)
        put("timezoneOffsetMinutes", timezoneOffsetMinutes)
        put("totalOpenMinutes", totalOpenMinutes)
        put("usableOpenMinutes", usableOpenMinutes)
        put("plannedMinutes", plannedMinutes)
        put("remainingPendingCount", remainingPendingCount)
        put("completedTodayCount", completedTodayCount)
        if (activeBlockLabel != null) put("activeBlockLabel", activeBlockLabel)
        if (activeBlockCategory != null) put("activeBlockCategory", activeBlockCategory)
        if (nextOpenMinute != null) put("nextOpenMinute", nextOpenMinute)
        put("upNext", JSONArray().apply { upNext.forEach { put(it.toJson()) } })
        put("incomingHelpRequests", JSONArray().apply { incomingHelpRequests.forEach { put(it.toJson()) } })
        put("pendingProposal", pendingProposal.toJson())
        if (familyId != null) put("familyId", familyId)
        if (defaultPartnerUserId != null) put("defaultPartnerUserId", defaultPartnerUserId)
        if (defaultPartnerName != null) put("defaultPartnerName", defaultPartnerName)
    }

    companion object {
        fun fromJsonString(raw: String): WearDayPlanSnapshot? {
            if (raw.isBlank()) return null
            return try {
                fromJson(JSONObject(raw))
            } catch (_: Exception) {
                null
            }
        }

        fun fromJson(json: JSONObject): WearDayPlanSnapshot {
            val upNextList = mutableListOf<WearTileTask>()
            val upNextArr = json.optJSONArray("upNext")
            if (upNextArr != null) {
                for (i in 0 until upNextArr.length()) {
                    val obj = upNextArr.optJSONObject(i) ?: continue
                    upNextList.add(WearTileTask.fromJson(obj))
                }
            }

            val helpList = mutableListOf<WearTileHelpRequest>()
            val helpArr = json.optJSONArray("incomingHelpRequests")
            if (helpArr != null) {
                for (i in 0 until helpArr.length()) {
                    val obj = helpArr.optJSONObject(i) ?: continue
                    helpList.add(WearTileHelpRequest.fromJson(obj))
                }
            }

            val rawActiveLabel = json.optString("activeBlockLabel", "").trim().ifEmpty { null }
            val rawActiveCat = json.optString("activeBlockCategory", "").trim().ifEmpty { null }
            val nextOpen = if (json.has("nextOpenMinute") && !json.isNull("nextOpenMinute")) {
                json.optInt("nextOpenMinute")
            } else {
                null
            }

            return WearDayPlanSnapshot(
                day = json.optString("day", ""),
                generatedAt = json.optString("generatedAt", ""),
                timezoneOffsetMinutes = json.optInt("timezoneOffsetMinutes", 0),
                totalOpenMinutes = json.optInt("totalOpenMinutes", 0),
                usableOpenMinutes = json.optInt("usableOpenMinutes", 0),
                plannedMinutes = json.optInt("plannedMinutes", 0),
                remainingPendingCount = json.optInt("remainingPendingCount", 0),
                completedTodayCount = json.optInt("completedTodayCount", 0),
                activeBlockLabel = rawActiveLabel,
                activeBlockCategory = rawActiveCat,
                nextOpenMinute = nextOpen,
                upNext = upNextList,
                incomingHelpRequests = helpList,
                pendingProposal = WearTileProposalSummary.fromJson(json.optJSONObject("pendingProposal")),
                familyId = json.optString("familyId", "").trim().ifEmpty { null },
                defaultPartnerUserId = json.optString("defaultPartnerUserId", "").trim().ifEmpty { null },
                defaultPartnerName = json.optString("defaultPartnerName", "").trim().ifEmpty { null },
            )
        }
    }
}

data class WearProposalChangeItem(
    val id: String,
    val type: String,
    val title: String,
    val reason: String,
    val targetDay: String? = null,
    val proposedStartMinute: Int? = null,
) {
    val isActionable: Boolean
        get() = type != "overbookedConflict" && id.isNotBlank()

    fun shortDescription(): String = when (type) {
        "punt" -> "Move \"$title\" -> ${targetDay ?: "later"}"
        "skip" -> "Skip \"$title\" today"
        "borrowFun" -> "Borrow Fun for \"$title\""
        "shift" -> {
            val timeStr = proposedStartMinute?.let { WearTimeFormatter.formatMinuteOfDay(it) } ?: "later"
            "Shift \"$title\" -> $timeStr"
        }
        "overbookedConflict" -> "Conflict: \"$title\" won't fit"
        else -> "$title: $reason"
    }

    companion object {
        fun fromJson(json: JSONObject): WearProposalChangeItem = WearProposalChangeItem(
            id = json.optString("id", ""),
            type = json.optString("type", ""),
            title = json.optString("title", ""),
            reason = json.optString("reason", ""),
            targetDay = json.optString("targetDay", "").trim().ifEmpty { null },
            proposedStartMinute = if (json.has("proposedStartMinute") && !json.isNull("proposedStartMinute")) {
                json.optInt("proposedStartMinute")
            } else {
                null
            },
        )
    }
}

data class WearReplanPreview(
    val day: String,
    val nowMinuteOfDay: Int,
    val delayMinutes: Int,
    val hasMajorChanges: Boolean,
    val changes: List<WearProposalChangeItem>,
    val previewSnapshot: WearDayPlanSnapshot?,
) {
    val actionableChangeIds: List<String>
        get() = changes.filter { it.isActionable }.map { it.id }
}

/**
 * Offline action queued in DataStore and drained by [WearSyncWorker] when
 * Watch Wi-Fi/LTE connectivity returns.
 */
data class QueuedWearAction(
    val id: String,
    val type: String, // "complete_task" | "respond_help" | "replan_apply" | "request_help"
    val payloadJson: String,
    val createdAtEpochMs: Long,
) {
    fun toJson(): JSONObject = JSONObject().apply {
        put("id", id)
        put("type", type)
        put("payloadJson", payloadJson)
        put("createdAtEpochMs", createdAtEpochMs)
    }

    companion object {
        const val TYPE_COMPLETE_TASK = "complete_task"
        const val TYPE_RESPOND_HELP = "respond_help"
        const val TYPE_REPLAN_APPLY = "replan_apply"
        const val TYPE_REQUEST_HELP = "request_help"

        fun completeTask(instanceId: String, nowMs: Long): QueuedWearAction {
            val payload = JSONObject().apply {
                put("instanceId", instanceId)
            }
            return QueuedWearAction(
                id = "complete:$instanceId",
                type = TYPE_COMPLETE_TASK,
                payloadJson = payload.toString(),
                createdAtEpochMs = nowMs,
            )
        }

        fun respondHelp(
            familyId: String,
            requestId: String,
            action: String,
            nowMs: Long,
        ): QueuedWearAction {
            val payload = JSONObject().apply {
                put("familyId", familyId)
                put("requestId", requestId)
                put("action", action)
            }
            return QueuedWearAction(
                id = "help:$requestId",
                type = TYPE_RESPOND_HELP,
                payloadJson = payload.toString(),
                createdAtEpochMs = nowMs,
            )
        }

        /**
         * Persists a user-confirmed replan proposal (capturing the exact previewed
         * [day], [nowMinuteOfDay], and [selectedChangeIds]) so offline retry never
         * mutates unconfirmed tasks or rolls over onto a different day.
         */
        fun confirmedReplanApply(
            day: String,
            nowMinuteOfDay: Int,
            delayMinutes: Int,
            selectedChangeIds: List<String>,
            nowMs: Long,
        ): QueuedWearAction {
            val payload = JSONObject().apply {
                put("day", day)
                put("nowMinuteOfDay", nowMinuteOfDay)
                put("delayMinutes", delayMinutes)
                put("selectedChangeIds", JSONArray().apply { selectedChangeIds.forEach { put(it) } })
                put("apply", true)
            }
            return QueuedWearAction(
                id = "replan:$day:$delayMinutes:$nowMinuteOfDay",
                type = TYPE_REPLAN_APPLY,
                payloadJson = payload.toString(),
                createdAtEpochMs = nowMs,
            )
        }

        fun requestHelp(
            familyId: String,
            instanceId: String,
            scheduleId: String,
            targetUserId: String,
            taskTitle: String,
            scheduledDay: String,
            isFamilyTask: Boolean,
            nowMs: Long,
        ): QueuedWearAction {
            val payload = JSONObject().apply {
                put("familyId", familyId)
                put("instanceId", instanceId)
                put("scheduleId", scheduleId)
                put("targetUserId", targetUserId)
                put("taskTitle", taskTitle)
                put("scheduledDate", scheduledDay)
                put("isFamilyTask", isFamilyTask)
                put("reason", "running_behind")
            }
            return QueuedWearAction(
                id = "reqhelp:$instanceId:$targetUserId",
                type = TYPE_REQUEST_HELP,
                payloadJson = payload.toString(),
                createdAtEpochMs = nowMs,
            )
        }

        fun parseQueue(raw: String): List<QueuedWearAction> {
            if (raw.isBlank()) return emptyList()
            return try {
                val arr = JSONArray(raw)
                val out = mutableListOf<QueuedWearAction>()
                for (i in 0 until arr.length()) {
                    val obj = arr.optJSONObject(i) ?: continue
                    val id = obj.optString("id", "")
                    val type = obj.optString("type", "")
                    val payloadJson = obj.optString("payloadJson", "{}")
                    val created = obj.optLong("createdAtEpochMs", 0L)
                    if (id.isNotEmpty() && type.isNotEmpty()) {
                        out.add(QueuedWearAction(id, type, payloadJson, created))
                    }
                }
                out
            } catch (_: Exception) {
                emptyList()
            }
        }

        fun encodeQueue(actions: List<QueuedWearAction>): String {
            val arr = JSONArray()
            actions.forEach { arr.put(it.toJson()) }
            return arr.toString()
        }

        /** Appends [action], replacing any prior queued action with the same [id]. */
        fun enqueueDeduplicated(
            existing: List<QueuedWearAction>,
            action: QueuedWearAction,
        ): List<QueuedWearAction> {
            return existing.filterNot { it.id == action.id } + action
        }

        fun isConfirmedReplanStale(payload: JSONObject, todayIso: String): Boolean {
            val targetDay = payload.optString("day", "").trim()
            if (targetDay.isEmpty()) return true
            return targetDay != todayIso
        }
    }
}

object WearTimeFormatter {
    fun formatMinuteOfDay(minuteOfDay: Int): String {
        val safe = minuteOfDay.coerceIn(0, 1439)
        val hour24 = safe / 60
        val minute = safe % 60
        val suffix = if (hour24 < 12) "a" else "p"
        val hour12 = when {
            hour24 == 0 -> 12
            hour24 > 12 -> hour24 - 12
            else -> hour24
        }
        return if (minute == 0) {
            "$hour12$suffix"
        } else {
            val minPad = minute.toString().padStart(2, '0')
            "$hour12:$minPad$suffix"
        }
    }

    fun formatDurationCompact(minutes: Int): String {
        val safe = minutes.coerceAtLeast(0)
        val h = safe / 60
        val m = safe % 60
        return when {
            h > 0 && m > 0 -> "${h}h${m}m"
            h > 0 -> "${h}h"
            else -> "${m}m"
        }
    }
}
