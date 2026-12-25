package com.mweastwood.nothing_ever_happens.wear

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class WearDayPlanModelsTest {

    private val sampleSnapshotJson = """
        {
          "day": "2026-12-28",
          "generatedAt": "2026-12-28T10:00:00.000Z",
          "timezoneOffsetMinutes": -480,
          "totalOpenMinutes": 360,
          "usableOpenMinutes": 300,
          "plannedMinutes": 105,
          "remainingPendingCount": 3,
          "completedTodayCount": 2,
          "activeBlockLabel": "Work",
          "activeBlockCategory": "work",
          "nextOpenMinute": 1020,
          "upNext": [
            {
              "instanceId": "I-1",
              "scheduleId": "S-1",
              "title": "Prep Dinner",
              "startMinute": 1020,
              "endMinute": 1065,
              "isPinned": false,
              "isFamily": true,
              "priority": "high",
              "overbookPolicy": "mustDo"
            },
            {
              "instanceId": "I-2",
              "scheduleId": "S-2",
              "title": "Water Plants",
              "startMinute": 1065,
              "endMinute": 1095,
              "isPinned": false,
              "isFamily": false,
              "priority": "medium",
              "overbookPolicy": "punt"
            }
          ],
          "incomingHelpRequests": [
            {
              "requestId": "HR-1",
              "familyId": "fam-1",
              "taskTitle": "Walk Dog",
              "requestedByName": "Bob",
              "note": "Stuck in traffic"
            }
          ],
          "pendingProposal": {
            "shiftCount": 1,
            "puntCount": 1,
            "skipCount": 0,
            "funBorrowCount": 0,
            "conflictCount": 0
          },
          "familyId": "fam-1",
          "defaultPartnerUserId": "user-bob",
          "defaultPartnerName": "Bob"
        }
    """.trimIndent()

    @Test
    fun parsesCoreDayPlanTileSnapshotSchemaAndRoundTrips() {
        val snapshot = WearDayPlanSnapshot.fromJsonString(sampleSnapshotJson)
        assertNotNull(snapshot)
        snapshot!!

        assertEquals("2026-12-28", snapshot.day)
        assertEquals(-480, snapshot.timezoneOffsetMinutes)
        assertEquals(300, snapshot.usableOpenMinutes)
        assertEquals(105, snapshot.plannedMinutes)
        assertEquals(3, snapshot.remainingPendingCount)
        assertEquals(2, snapshot.completedTodayCount)
        assertEquals("Work", snapshot.activeBlockLabel)
        assertEquals(1020, snapshot.nextOpenMinute)
        assertEquals(2, snapshot.upNext.size)
        assertEquals(45, snapshot.upNext[0].durationMinutes)
        assertTrue(snapshot.upNext[0].isFamily)
        assertEquals(1, snapshot.incomingHelpRequests.size)
        assertEquals("HR-1", snapshot.incomingHelpRequests[0].requestId)
        assertEquals("Stuck in traffic", snapshot.incomingHelpRequests[0].note)
        assertTrue(snapshot.pendingProposal.hasMajorChanges)
        assertEquals("fam-1", snapshot.familyId)
        assertEquals("Bob", snapshot.defaultPartnerName)

        val roundTripped = WearDayPlanSnapshot.fromJsonString(snapshot.toJson().toString())
        assertEquals(snapshot, roundTripped)
    }

    @Test
    fun optimisticCompletionUpdatesCountsAndPlannedMinutes() {
        val snapshot = WearDayPlanSnapshot.fromJsonString(sampleSnapshotJson)!!
        val updated = snapshot.withOptimisticTaskCompleted("I-1")

        assertEquals(1, updated.upNext.size)
        assertEquals("I-2", updated.upNext[0].instanceId)
        assertEquals(3, updated.completedTodayCount)
        assertEquals(2, updated.remainingPendingCount)
        assertEquals(60, updated.plannedMinutes)
    }

    @Test
    fun optimisticHelpHandledRemovesAlertCard() {
        val snapshot = WearDayPlanSnapshot.fromJsonString(sampleSnapshotJson)!!
        val updated = snapshot.withOptimisticHelpHandled("HR-1")

        assertTrue(updated.incomingHelpRequests.isEmpty())
    }

    @Test
    fun headerSubtitleShowsActiveBlockOrCapacityAndSyncState() {
        val snapshot = WearDayPlanSnapshot.fromJsonString(sampleSnapshotJson)!!
        assertEquals("Work • Free 5p", snapshot.headerSubtitle(pendingSyncCount = 0))
        assertEquals("Work • Free 5p • Syncing", snapshot.headerSubtitle(pendingSyncCount = 2))

        val openSnapshot = snapshot.copy(activeBlockLabel = null, nextOpenMinute = null)
        assertEquals("1h45m / 5h • 2 done", openSnapshot.headerSubtitle())
    }

    @Test
    fun offlineActionQueueSerializesAndDeduplicatesById() {
        val a1 = QueuedWearAction.completeTask("I-1", 1000L)
        val a2 = QueuedWearAction.respondHelp("fam-1", "HR-1", "accept", 2000L)
        val a2Override = QueuedWearAction.respondHelp("fam-1", "HR-1", "decline", 3000L)

        var queue = emptyList<QueuedWearAction>()
        queue = QueuedWearAction.enqueueDeduplicated(queue, a1)
        queue = QueuedWearAction.enqueueDeduplicated(queue, a2)
        queue = QueuedWearAction.enqueueDeduplicated(queue, a2Override)

        assertEquals(2, queue.size)
        assertEquals("complete:I-1", queue[0].id)
        assertEquals("help:HR-1", queue[1].id)
        assertTrue(queue[1].payloadJson.contains("decline"))

        val encoded = QueuedWearAction.encodeQueue(queue)
        val decoded = QueuedWearAction.parseQueue(encoded)
        assertEquals(queue, decoded)
    }

    @Test
    fun timeFormatterFormatsMinutesAndDurationsCleanly() {
        assertEquals("12a", WearTimeFormatter.formatMinuteOfDay(0))
        assertEquals("8:30a", WearTimeFormatter.formatMinuteOfDay(8 * 60 + 30))
        assertEquals("12p", WearTimeFormatter.formatMinuteOfDay(12 * 60))
        assertEquals("5p", WearTimeFormatter.formatMinuteOfDay(17 * 60))
        assertEquals("11:45p", WearTimeFormatter.formatMinuteOfDay(23 * 60 + 45))

        assertEquals("45m", WearTimeFormatter.formatDurationCompact(45))
        assertEquals("2h", WearTimeFormatter.formatDurationCompact(120))
        assertEquals("1h30m", WearTimeFormatter.formatDurationCompact(90))
    }

    @Test
    fun invalidJsonReturnsNullSafely() {
        assertNull(WearDayPlanSnapshot.fromJsonString(""))
        assertNull(WearDayPlanSnapshot.fromJsonString("{broken"))
        assertFalse(WearTileProposalSummary(shiftCount = 2).hasMajorChanges)
    }

    @Test
    fun applyPendingOptimisticActionsPreservesConcurrentTapsAcrossFetch() {
        val freshFromServer = WearDayPlanSnapshot.fromJsonString(sampleSnapshotJson)!!
        val pending = listOf(
            QueuedWearAction.completeTask("I-1", 1000L),
            QueuedWearAction.respondHelp("fam-1", "HR-1", "accept", 1500L),
        )
        val reconciled = freshFromServer.applyPendingOptimisticActions(pending)
        assertEquals(1, reconciled.upNext.size)
        assertEquals("I-2", reconciled.upNext[0].instanceId)
        assertEquals(3, reconciled.completedTodayCount)
        assertTrue(reconciled.incomingHelpRequests.isEmpty())
    }

    @Test
    fun confirmedReplanApplyPinsDayMinuteSelectionAndDetectsStaleDay() {
        val action = QueuedWearAction.confirmedReplanApply(
            day = "2026-12-28",
            nowMinuteOfDay = 1110,
            delayMinutes = 30,
            selectedChangeIds = listOf("punt:I-1", "skip:I-2"),
            nowMs = 5000L,
        )
        val payload = org.json.JSONObject(action.payloadJson)
        assertFalse(QueuedWearAction.isConfirmedReplanStale(payload, "2026-12-28"))
        assertTrue(QueuedWearAction.isConfirmedReplanStale(payload, "2026-12-29"))
        assertEquals(1110, payload.getInt("nowMinuteOfDay"))
        assertEquals(2, payload.getJSONArray("selectedChangeIds").length())
    }
}
