package com.mweastwood.nothing_ever_happens.wear

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.view.Gravity
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.activity.ComponentActivity
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import androidx.credentials.CredentialManager
import androidx.credentials.GetCredentialRequest
import androidx.lifecycle.lifecycleScope
import androidx.wear.tiles.TileService
import com.google.android.libraries.identity.googleid.GetGoogleIdOption
import com.google.android.libraries.identity.googleid.GoogleIdTokenCredential
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.auth.GoogleAuthProvider
import com.google.firebase.messaging.FirebaseMessaging
import kotlinx.coroutines.launch
import kotlinx.coroutines.tasks.await
import org.json.JSONObject

/**
 * Minimal standalone Wear OS activity supporting:
 * 1. Credential Manager Google Sign-In -> Firebase Auth (direct watch Wi-Fi/LTE auth)
 * 2. Confirm-first "+30m Behind" replan preview & confirmation
 * 3. Quick "Ask Partner" help request for upcoming tasks
 */
class WearSignInActivity : ComponentActivity() {

    private lateinit var auth: FirebaseAuth
    private lateinit var cache: WearTileCache
    private lateinit var client: WearBackendClient
    private lateinit var container: LinearLayout

    private val requestNotificationPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { _ ->
        // Channel is already initialized; FCM pushes work whenever permission is granted.
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        auth = FirebaseAuth.getInstance()
        cache = WearTileCache(applicationContext)
        client = WearBackendClient(auth)

        // Ensure partner_help_channel exists before background FCM notifications arrive.
        WearMessagingService.ensureNotificationChannel(applicationContext)

        val scroll = ScrollView(this).apply {
            setBackgroundColor(Color.BLACK)
        }
        container = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(24, 32, 24, 48)
        }
        scroll.addView(container)
        setContentView(scroll)

        val mode = intent?.getStringExtra(EXTRA_MODE) ?: MODE_HOME
        renderForMode(mode)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val mode = intent.getStringExtra(EXTRA_MODE) ?: MODE_HOME
        renderForMode(mode)
    }

    private fun ensureNotificationPermissionRequested() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
        val granted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
        if (!granted) {
            requestNotificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    private fun renderForMode(mode: String) {
        val user = auth.currentUser
        if (user == null) {
            renderSignedOutUi()
            return
        }
        ensureNotificationPermissionRequested()
        when (mode) {
            MODE_REPLAN_30M -> renderReplanPreviewUi(delayMinutes = 30)
            MODE_ASK_PARTNER -> renderAskPartnerUi()
            else -> renderSignedInHomeUi(user.displayName ?: user.email ?: "Signed in")
        }
    }

    private fun renderSignedOutUi(statusMessage: String? = null) {
        container.removeAllViews()
        addTitle(getString(R.string.sign_in_title))
        addBody(statusMessage ?: getString(R.string.sign_in_subtitle))
        addActionButton(getString(R.string.sign_in_button), primary = true) {
            startGoogleSignIn()
        }
    }

    private fun renderSignedInHomeUi(userLabel: String, statusMessage: String? = null) {
        container.removeAllViews()
        addTitle(userLabel)
        if (!statusMessage.isNullOrBlank()) {
            addBody(statusMessage)
        }

        addActionButton(getString(R.string.running_behind_button), primary = true) {
            renderReplanPreviewUi(delayMinutes = 30)
        }
        addActionButton(getString(R.string.ask_partner_button)) {
            renderAskPartnerUi()
        }
        addActionButton(getString(R.string.refresh_button)) {
            WearSyncWorker.enqueueImmediate(applicationContext)
            renderSignedInHomeUi(userLabel, "Sync queued over watch network…")
        }
        addActionButton(getString(R.string.sign_out_button)) {
            lifecycleScope.launch {
                // Remove watch FCM device token BEFORE signing out so private pushes stop immediately.
                WearMessagingService.unregisterWatchDeviceToken(applicationContext)
                WearSyncWorker.cancelAll(applicationContext)
                auth.signOut()
                cache.clearSessionCache()
                TileService.getUpdater(applicationContext)
                    .requestUpdate(DayPlanTileService::class.java)
                renderSignedOutUi("Signed out")
            }
        }
    }

    private fun renderReplanPreviewUi(delayMinutes: Int) {
        container.removeAllViews()
        addTitle("+${delayMinutes}m Behind")
        addBody("Checking schedule impact…")

        lifecycleScope.launch {
            val (res, preview) = client.previewReplan(delayMinutes)
            container.removeAllViews()
            addTitle("+${delayMinutes}m Behind")

            if (!res.isSuccess || preview == null) {
                // Confirm-first safety: NEVER silently queue an unpreviewed replan while offline.
                addBody(res.error ?: "Watch is offline. Connect to preview changes before applying.")
                addActionButton("Retry", primary = true) {
                    renderReplanPreviewUi(delayMinutes)
                }
                addActionButton(getString(R.string.cancel_button)) { finish() }
                return@launch
            }

            if (preview.changes.isEmpty()) {
                addBody("Everything still fits! No tasks need to move.")
                addActionButton("Done", primary = true) { finish() }
                return@launch
            }

            preview.changes.take(4).forEach { change ->
                addBody("• ${change.shortDescription()}")
            }
            if (preview.changes.size > 4) {
                addBody("+ ${preview.changes.size - 4} more adjustments")
            }

            if (preview.actionableChangeIds.isNotEmpty()) {
                addActionButton(getString(R.string.confirm_replan_button), primary = true) {
                    confirmApplyReplan(preview)
                }
            }
            addActionButton(getString(R.string.cancel_button)) { finish() }
        }
    }

    private fun confirmApplyReplan(preview: WearReplanPreview) {
        container.removeAllViews()
        addTitle("Applying…")
        val selectedIds = preview.actionableChangeIds
        lifecycleScope.launch {
            val (res, updatedSnap) = client.applyReplan(
                delayMinutes = preview.delayMinutes,
                day = preview.day,
                nowMinuteOfDay = preview.nowMinuteOfDay,
                selectedChangeIds = selectedIds,
            )
            if (res.isSuccess && updatedSnap != null) {
                cache.saveSnapshotPreservingPendingOptimistic(updatedSnap)
                TileService.getUpdater(applicationContext)
                    .requestUpdate(DayPlanTileService::class.java)
                finish()
            } else if (res.isPermanentClientError) {
                container.removeAllViews()
                addTitle("Couldn't Apply")
                addBody(res.error ?: "Schedule changed; please review again.")
                addActionButton("Back") { finish() }
            } else {
                // Queue the exact user-confirmed day, minute, and selected change IDs.
                cache.enqueueAction(
                    QueuedWearAction.confirmedReplanApply(
                        day = preview.day,
                        nowMinuteOfDay = preview.nowMinuteOfDay,
                        delayMinutes = preview.delayMinutes,
                        selectedChangeIds = selectedIds,
                        nowMs = System.currentTimeMillis(),
                    ),
                )
                WearSyncWorker.enqueueImmediate(applicationContext)
                finish()
            }
        }
    }

    private fun renderAskPartnerUi() {
        container.removeAllViews()
        addTitle(getString(R.string.ask_partner_button))
        lifecycleScope.launch {
            val snapshot = cache.getSnapshot()
            val familyId = snapshot?.familyId
            val partnerId = snapshot?.defaultPartnerUserId
            val partnerName = snapshot?.defaultPartnerName ?: "Partner"
            val tasks = snapshot?.upNext.orEmpty()

            if (familyId.isNullOrBlank() || partnerId.isNullOrBlank()) {
                addBody("No family partner linked yet.")
                addActionButton("Back") { finish() }
                return@launch
            }
            if (tasks.isEmpty()) {
                addBody("No upcoming tasks to hand off.")
                addActionButton("Back") { finish() }
                return@launch
            }

            addBody("Ask $partnerName to take:")
            tasks.forEach { task ->
                addActionButton(task.title, primary = false) {
                    sendPartnerHelpRequest(
                        familyId = familyId,
                        partnerId = partnerId,
                        partnerName = partnerName,
                        task = task,
                        day = snapshot.day,
                    )
                }
            }
            addActionButton(getString(R.string.cancel_button)) { finish() }
        }
    }

    private fun sendPartnerHelpRequest(
        familyId: String,
        partnerId: String,
        partnerName: String,
        task: WearTileTask,
        day: String,
    ) {
        container.removeAllViews()
        addTitle("Asking $partnerName…")
        lifecycleScope.launch {
            val action = QueuedWearAction.requestHelp(
                familyId = familyId,
                instanceId = task.instanceId,
                scheduleId = task.scheduleId,
                targetUserId = partnerId,
                taskTitle = task.title,
                scheduledDay = day,
                isFamilyTask = task.isFamily,
                nowMs = System.currentTimeMillis(),
            )
            val res = client.requestPartnerHelp(JSONObject(action.payloadJson))
            when {
                res.isSuccess -> finish()
                res.isPermanentClientError -> {
                    container.removeAllViews()
                    addTitle("Couldn't Send")
                    addBody(res.error ?: "Unable to request help for this task.")
                    addActionButton("Back") { finish() }
                }
                else -> {
                    cache.enqueueAction(action)
                    WearSyncWorker.enqueueImmediate(applicationContext)
                    finish()
                }
            }
        }
    }

    private fun startGoogleSignIn() {
        val webClientIdResId = resources.getIdentifier(
            "default_web_client_id",
            "string",
            packageName,
        )
        val serverClientId = if (webClientIdResId != 0) getString(webClientIdResId) else ""
        if (serverClientId.isBlank()) {
            renderSignedOutUi("Missing default_web_client_id in google-services.json")
            return
        }

        renderSignedOutUi("Signing in…")
        lifecycleScope.launch {
            try {
                val credentialManager = CredentialManager.create(this@WearSignInActivity)
                val googleIdOption = GetGoogleIdOption.Builder()
                    .setFilterByAuthorizedAccounts(false)
                    .setServerClientId(serverClientId)
                    .build()
                val request = GetCredentialRequest.Builder()
                    .addCredentialOption(googleIdOption)
                    .build()

                val response = credentialManager.getCredential(
                    context = this@WearSignInActivity,
                    request = request,
                )
                val googleIdTokenCredential = GoogleIdTokenCredential.createFrom(response.credential.data)
                val firebaseCred = GoogleAuthProvider.getCredential(googleIdTokenCredential.idToken, null)
                auth.signInWithCredential(firebaseCred).await()

                ensureNotificationPermissionRequested()

                // Register this watch's standalone FCM token so partner help pushes arrive without phone.
                try {
                    val fcmToken = FirebaseMessaging.getInstance().token.await()
                    if (!fcmToken.isNullOrBlank()) {
                        WearMessagingService.registerWatchDeviceToken(applicationContext, fcmToken)
                    }
                } catch (_: Exception) {
                    // Token will retry in WearMessagingService.onNewToken
                }

                WearSyncWorker.schedulePeriodicRefresh(applicationContext)
                WearSyncWorker.enqueueImmediate(applicationContext)
                TileService.getUpdater(applicationContext)
                    .requestUpdate(DayPlanTileService::class.java)

                val userLabel = auth.currentUser?.displayName ?: auth.currentUser?.email ?: "Signed in"
                renderSignedInHomeUi(userLabel, "Connected! Add Today's Plan Tile.")
            } catch (e: Exception) {
                renderSignedOutUi("Sign-in failed: ${e.message ?: "Please retry"}")
            }
        }
    }

    private fun addTitle(text: String) {
        container.addView(
            TextView(this).apply {
                this.text = text
                textSize = 15f
                setTextColor(Color.parseColor("#7DD3FC"))
                gravity = Gravity.CENTER
                setPadding(0, 0, 0, 8)
            },
        )
    }

    private fun addBody(text: String) {
        container.addView(
            TextView(this).apply {
                this.text = text
                textSize = 12f
                setTextColor(Color.parseColor("#E2E8F0"))
                gravity = Gravity.CENTER
                setPadding(0, 4, 0, 8)
            },
        )
    }

    private fun addActionButton(label: String, primary: Boolean = false, onClick: () -> Unit) {
        container.addView(
            Button(this).apply {
                text = label
                isAllCaps = false
                textSize = 12f
                setTextColor(if (primary) Color.parseColor("#0F172A") else Color.WHITE)
                setBackgroundColor(
                    if (primary) Color.parseColor("#7DD3FC") else Color.parseColor("#1F2937"),
                )
                val params = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply {
                    topMargin = 8
                }
                layoutParams = params
                setOnClickListener { onClick() }
            },
        )
    }

    companion object {
        const val EXTRA_MODE = "wear_activity_mode"
        const val MODE_HOME = "home"
        const val MODE_SIGN_IN = "sign_in"
        const val MODE_REPLAN_30M = "replan_30m"
        const val MODE_ASK_PARTNER = "ask_partner"
    }
}
