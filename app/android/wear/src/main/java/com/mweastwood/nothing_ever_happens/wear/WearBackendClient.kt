package com.mweastwood.nothing_ever_happens.wear

import com.google.firebase.FirebaseApp
import com.google.firebase.auth.FirebaseAuth
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.tasks.await
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedReader
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.time.LocalDate
import java.time.LocalTime
import java.util.TimeZone

data class WearApiResponse(
    val statusCode: Int,
    val body: JSONObject?,
    val error: String? = null,
) {
    val isSuccess: Boolean
        get() = statusCode in 200..299 && (body?.optBoolean("success", true) ?: true)

    val isPermanentClientError: Boolean
        get() = statusCode in 400..499 && statusCode != 401 && statusCode != 408 && statusCode != 429
}

/**
 * Direct-to-backend HTTPS client for standalone Wear OS over Watch Wi-Fi/LTE.
 * Uses Firebase Auth ID tokens (with automatic 1x force-refresh retry on HTTP 401)
 * and talks directly to the shared Cloud Functions API — no phone bridge required.
 */
class WearBackendClient(
    private val auth: FirebaseAuth = FirebaseAuth.getInstance(),
    private val baseUrlOverride: String? = null,
) {

    fun resolveBaseUrl(): String {
        if (!baseUrlOverride.isNullOrBlank()) {
            return baseUrlOverride.trimEnd('/')
        }
        val projectId = try {
            FirebaseApp.getInstance().options.projectId
        } catch (_: Exception) {
            null
        }
        return if (!projectId.isNullOrBlank()) {
            "https://us-central1-$projectId.cloudfunctions.net"
        } else {
            BuildConfig.CLOUD_FUNCTIONS_BASE_URL.trimEnd('/')
        }
    }

    fun currentTimezoneOffsetMinutes(): Int {
        return TimeZone.getDefault().getOffset(System.currentTimeMillis()) / 60000
    }

    fun currentLocalMinuteOfDay(): Int {
        val now = LocalTime.now()
        return (now.hour * 60 + now.minute).coerceIn(0, 1440)
    }

    fun currentLocalDayIso(): String = LocalDate.now().toString()

    suspend fun fetchDayPlan(): Pair<WearApiResponse, WearDayPlanSnapshot?> {
        val tzOffset = currentTimezoneOffsetMinutes()
        val res = executeAuthorizedRequest(
            method = "GET",
            pathAndQuery = "/dayPlan?tzOffsetMinutes=$tzOffset",
            jsonBody = null,
        )
        val snapObj = res.body?.optJSONObject("snapshot")
        val snapshot = snapObj?.let { WearDayPlanSnapshot.fromJson(it) }
        return res to snapshot
    }

    suspend fun completeTask(
        instanceId: String,
        uncomplete: Boolean = false,
    ): Pair<WearApiResponse, WearDayPlanSnapshot?> {
        val payload = JSONObject().apply {
            put("instanceId", instanceId)
            put("uncomplete", uncomplete)
            put("tzOffsetMinutes", currentTimezoneOffsetMinutes())
            put("platform", "wear_os")
        }
        val res = executeAuthorizedRequest("POST", "/completeTask", payload)
        val snapObj = res.body?.optJSONObject("snapshot")
        val snapshot = snapObj?.let { WearDayPlanSnapshot.fromJson(it) }
        return res to snapshot
    }

    suspend fun previewReplan(delayMinutes: Int = 30): Pair<WearApiResponse, WearReplanPreview?> {
        val dayIso = currentLocalDayIso()
        val nowMinute = currentLocalMinuteOfDay()
        val payload = JSONObject().apply {
            put("date", dayIso)
            put("nowMinuteOfDay", nowMinute)
            put("delayMinutes", delayMinutes)
            put("apply", false)
            put("tzOffsetMinutes", currentTimezoneOffsetMinutes())
            put("platform", "wear_os")
        }
        val res = executeAuthorizedRequest("POST", "/replanDay", payload)
        if (!res.isSuccess || res.body == null) return res to null

        val proposalObj = res.body.optJSONObject("proposal")
        val changesArr = proposalObj?.optJSONArray("changes")
        val changes = mutableListOf<WearProposalChangeItem>()
        if (changesArr != null) {
            for (i in 0 until changesArr.length()) {
                val obj = changesArr.optJSONObject(i) ?: continue
                changes.add(WearProposalChangeItem.fromJson(obj))
            }
        }
        val snap = res.body.optJSONObject("snapshot")?.let { WearDayPlanSnapshot.fromJson(it) }
        val resolvedDay = proposalObj?.optString("day", "")?.ifBlank { dayIso } ?: dayIso
        return res to WearReplanPreview(
            day = resolvedDay,
            nowMinuteOfDay = nowMinute,
            delayMinutes = delayMinutes,
            hasMajorChanges = proposalObj?.optBoolean("hasMajorChanges", false) ?: false,
            changes = changes,
            previewSnapshot = snap,
        )
    }

    suspend fun applyReplan(
        delayMinutes: Int = 30,
        day: String? = null,
        nowMinuteOfDay: Int? = null,
        selectedChangeIds: List<String>? = null,
    ): Pair<WearApiResponse, WearDayPlanSnapshot?> {
        val payload = JSONObject().apply {
            if (!day.isNullOrBlank()) put("date", day)
            if (nowMinuteOfDay != null) put("nowMinuteOfDay", nowMinuteOfDay)
            put("delayMinutes", delayMinutes)
            if (selectedChangeIds != null) {
                put("selectedChangeIds", JSONArray().apply { selectedChangeIds.forEach { put(it) } })
            }
            put("apply", true)
            put("tzOffsetMinutes", currentTimezoneOffsetMinutes())
            put("platform", "wear_os")
        }
        val res = executeAuthorizedRequest("POST", "/replanDay", payload)
        val snap = res.body?.optJSONObject("snapshot")?.let { WearDayPlanSnapshot.fromJson(it) }
        return res to snap
    }

    suspend fun requestPartnerHelp(payload: JSONObject): WearApiResponse {
        return executeAuthorizedRequest("POST", "/requestPartnerHelp", payload)
    }

    suspend fun respondPartnerHelp(
        familyId: String,
        requestId: String,
        action: String,
    ): WearApiResponse {
        val payload = JSONObject().apply {
            put("familyId", familyId)
            put("requestId", requestId)
            put("action", action)
        }
        return executeAuthorizedRequest("POST", "/respondPartnerHelp", payload)
    }

    private suspend fun executeAuthorizedRequest(
        method: String,
        pathAndQuery: String,
        jsonBody: JSONObject?,
    ): WearApiResponse = withContext(Dispatchers.IO) {
        val user = auth.currentUser
            ?: return@withContext WearApiResponse(401, null, "Not signed in on watch")

        val initialToken = try {
            user.getIdToken(false).await().token
        } catch (e: Exception) {
            return@withContext WearApiResponse(401, null, e.message ?: "Failed to fetch auth token")
        }
        if (initialToken.isNullOrBlank()) {
            return@withContext WearApiResponse(401, null, "Missing Firebase ID token")
        }

        val firstAttempt = performHttp(method, pathAndQuery, initialToken, jsonBody)
        if (firstAttempt.statusCode != 401) {
            return@withContext firstAttempt
        }

        // Retry once with force-refreshed Firebase ID token on 401.
        val refreshedToken = try {
            user.getIdToken(true).await().token
        } catch (_: Exception) {
            return@withContext firstAttempt
        }
        if (refreshedToken.isNullOrBlank()) {
            return@withContext firstAttempt
        }
        performHttp(method, pathAndQuery, refreshedToken, jsonBody)
    }

    private fun performHttp(
        method: String,
        pathAndQuery: String,
        bearerToken: String,
        jsonBody: JSONObject?,
    ): WearApiResponse {
        var conn: HttpURLConnection? = null
        return try {
            val url = URL("${resolveBaseUrl()}$pathAndQuery")
            conn = (url.openConnection() as HttpURLConnection).apply {
                requestMethod = method
                connectTimeout = 15_000
                readTimeout = 15_000
                setRequestProperty("Authorization", "Bearer $bearerToken")
                setRequestProperty("Accept", "application/json")
                if (jsonBody != null) {
                    doOutput = true
                    setRequestProperty("Content-Type", "application/json; charset=utf-8")
                }
            }

            if (jsonBody != null) {
                OutputStreamWriter(conn.outputStream, Charsets.UTF_8).use { writer ->
                    writer.write(jsonBody.toString())
                    writer.flush()
                }
            }

            val code = conn.responseCode
            val stream = if (code in 200..299) conn.inputStream else conn.errorStream
            val rawText = if (stream != null) {
                BufferedReader(InputStreamReader(stream, Charsets.UTF_8)).use { it.readText() }
            } else {
                ""
            }
            val parsed = try {
                if (rawText.isNotBlank()) JSONObject(rawText) else null
            } catch (_: Exception) {
                null
            }
            val errMsg = parsed?.optString("error", "")?.ifEmpty { null }
                ?: if (code !in 200..299) "HTTP $code" else null
            WearApiResponse(code, parsed, errMsg)
        } catch (e: Exception) {
            WearApiResponse(0, null, e.message ?: "Network error")
        } finally {
            conn?.disconnect()
        }
    }
}
