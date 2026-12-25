package com.mweastwood.nothing_ever_happens.wear

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationManagerCompat
import androidx.wear.tiles.TileService
import com.google.firebase.auth.FirebaseAuth
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch

/**
 * Handles 1-tap Accept / Can't Today notification actions directly on the watch
 * without opening an activity or requiring the companion phone.
 */
class WearNotificationActionReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.hasExtra(EXTRA_NOTIFICATION_ID)) {
            val notificationId = intent.getIntExtra(EXTRA_NOTIFICATION_ID, 0)
            NotificationManagerCompat.from(context).cancel(notificationId)
        }

        if (FirebaseAuth.getInstance().currentUser == null) return

        val familyId = intent.getStringExtra(EXTRA_FAMILY_ID) ?: return
        val requestId = intent.getStringExtra(EXTRA_REQUEST_ID) ?: return
        val helpAction = intent.getStringExtra(EXTRA_HELP_ACTION) ?: return

        val pendingResult = goAsync()
        CoroutineScope(Dispatchers.IO).launch {
            try {
                val cache = WearTileCache(context.applicationContext)
                cache.applyOptimisticHelpHandled(requestId)
                cache.enqueueAction(
                    QueuedWearAction.respondHelp(
                        familyId = familyId,
                        requestId = requestId,
                        action = helpAction,
                        nowMs = System.currentTimeMillis(),
                    ),
                )
                WearSyncWorker.enqueueImmediate(context.applicationContext)
                TileService.getUpdater(context.applicationContext)
                    .requestUpdate(DayPlanTileService::class.java)
            } catch (_: Exception) {
                // Prevent uncaught coroutine exceptions from crashing the watch process.
            } finally {
                pendingResult.finish()
            }
        }
    }

    companion object {
        private const val EXTRA_FAMILY_ID = "family_id"
        private const val EXTRA_REQUEST_ID = "request_id"
        private const val EXTRA_HELP_ACTION = "help_action"
        private const val EXTRA_NOTIFICATION_ID = "notification_id"

        fun createIntent(
            context: Context,
            familyId: String,
            requestId: String,
            helpAction: String,
            notificationId: Int,
        ): Intent = Intent(context, WearNotificationActionReceiver::class.java).apply {
            putExtra(EXTRA_FAMILY_ID, familyId)
            putExtra(EXTRA_REQUEST_ID, requestId)
            putExtra(EXTRA_HELP_ACTION, helpAction)
            putExtra(EXTRA_NOTIFICATION_ID, notificationId)
        }
    }
}
