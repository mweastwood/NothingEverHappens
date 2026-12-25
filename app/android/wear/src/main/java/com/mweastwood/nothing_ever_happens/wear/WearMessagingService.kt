package com.mweastwood.nothing_ever_happens.wear

import android.Manifest
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.SetOptions
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.tasks.await
import kotlinx.coroutines.withTimeoutOrNull
import java.time.Instant

/**
 * Standalone Wear OS FCM service receiving high-priority partner-help pushes
 * directly over Watch Wi-Fi/LTE even when the phone is off or out of Bluetooth range.
 */
class WearMessagingService : FirebaseMessagingService() {

    override fun onNewToken(token: String) {
        super.onNewToken(token)
        // onNewToken runs on an FCM worker thread; execute bounded synchronous write so
        // Android does not tear down the service before Firestore persists the watch token.
        runBlocking {
            withTimeoutOrNull(10_000L) {
                registerWatchDeviceToken(applicationContext, token)
            }
        }
    }

    override fun onMessageReceived(message: RemoteMessage) {
        super.onMessageReceived(message)
        // Never display private notifications after the watch user has signed out.
        if (FirebaseAuth.getInstance().currentUser == null) return

        val data = message.data
        val type = data["type"] ?: return

        ensureNotificationChannel(applicationContext)

        when (type) {
            "partner_help_request" -> {
                val requestId = data["requestId"] ?: return
                val familyId = data["familyId"] ?: return
                val taskTitle = data["taskTitle"] ?: "Task"
                val requester = data["requestedByName"] ?: "Your partner"
                val note = data["note"]
                val body = if (!note.isNullOrBlank()) {
                    "$requester needs help: $note"
                } else {
                    "$requester asked if you can take \"$taskTitle\""
                }
                showPartnerHelpRequestNotification(
                    context = applicationContext,
                    requestId = requestId,
                    familyId = familyId,
                    title = "Help: $taskTitle",
                    body = body,
                )
                WearSyncWorker.enqueueImmediate(applicationContext)
            }
            "partner_help_response" -> {
                val title = message.notification?.title
                    ?: data["taskTitle"]?.let { "Update: $it" }
                    ?: "Partner Help Update"
                val status = data["status"] ?: ""
                val responder = data["responderName"] ?: "Partner"
                val body = message.notification?.body ?: when (status) {
                    "accepted" -> "$responder accepted your task."
                    "declined" -> "$responder can't take it today."
                    else -> "Your schedule was updated."
                }
                showSimpleNotification(
                    context = applicationContext,
                    notificationId = (data["requestId"] ?: "resp").hashCode(),
                    title = title,
                    body = body,
                )
                WearSyncWorker.enqueueImmediate(applicationContext)
            }
        }
    }

    companion object {
        const val CHANNEL_PARTNER_HELP = "partner_help_channel"

        suspend fun registerWatchDeviceToken(context: Context, fcmToken: String) {
            val user = FirebaseAuth.getInstance().currentUser ?: return
            if (fcmToken.isBlank()) return
            try {
                val deviceId = WearTileCache(context).getOrCreateDeviceId()
                val doc = mapOf(
                    "fcmToken" to fcmToken,
                    "platform" to "wear_os",
                    // Matches Flutter FcmPushService UTC ISO-8601 string schema.
                    "updatedAt" to Instant.now().toString(),
                )
                FirebaseFirestore.getInstance()
                    .collection("users")
                    .document(user.uid)
                    .collection("devices")
                    .document(deviceId)
                    .set(doc, SetOptions.merge())
                    .await()
            } catch (_: Exception) {
                // Will retry on next sign-in or token refresh
            }
        }

        /**
         * Removes this watch's FCM registration document under `users/{uid}/devices/{deviceId}`
         * BEFORE calling `FirebaseAuth.signOut()`, preventing private pushes to a signed-out watch.
         */
        suspend fun unregisterWatchDeviceToken(context: Context) {
            val user = FirebaseAuth.getInstance().currentUser ?: return
            try {
                val deviceId = WearTileCache(context).getExistingDeviceId() ?: return
                FirebaseFirestore.getInstance()
                    .collection("users")
                    .document(user.uid)
                    .collection("devices")
                    .document(deviceId)
                    .delete()
                    .await()
            } catch (_: Exception) {
                // Best-effort cleanup; onMessageReceived also guards against signed-out state.
            }
        }

        fun ensureNotificationChannel(context: Context) {
            val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (manager.getNotificationChannel(CHANNEL_PARTNER_HELP) != null) return
            val channel = NotificationChannel(
                CHANNEL_PARTNER_HELP,
                context.getString(R.string.partner_help_channel_name),
                NotificationManager.IMPORTANCE_HIGH,
            ).apply {
                description = context.getString(R.string.partner_help_channel_desc)
            }
            manager.createNotificationChannel(channel)
        }

        private fun hasNotificationPermission(context: Context): Boolean {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return true
            return ContextCompat.checkSelfPermission(
                context,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
        }

        private fun showPartnerHelpRequestNotification(
            context: Context,
            requestId: String,
            familyId: String,
            title: String,
            body: String,
        ) {
            if (!hasNotificationPermission(context)) return
            val notificationId = requestId.hashCode()

            val acceptIntent = WearNotificationActionReceiver.createIntent(
                context = context,
                familyId = familyId,
                requestId = requestId,
                helpAction = "accept",
                notificationId = notificationId,
            )
            val declineIntent = WearNotificationActionReceiver.createIntent(
                context = context,
                familyId = familyId,
                requestId = requestId,
                helpAction = "decline",
                notificationId = notificationId,
            )

            val acceptPending = PendingIntent.getBroadcast(
                context,
                notificationId * 31 + 1,
                acceptIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val declinePending = PendingIntent.getBroadcast(
                context,
                notificationId * 31 + 2,
                declineIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )

            val notification = NotificationCompat.Builder(context, CHANNEL_PARTNER_HELP)
                .setSmallIcon(R.drawable.ic_launcher_wear)
                .setContentTitle(title)
                .setContentText(body)
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setAutoCancel(true)
                .addAction(0, "Accept", acceptPending)
                .addAction(0, "Can't today", declinePending)
                .build()

            NotificationManagerCompat.from(context).notify(notificationId, notification)
        }

        private fun showSimpleNotification(
            context: Context,
            notificationId: Int,
            title: String,
            body: String,
        ) {
            if (!hasNotificationPermission(context)) return
            val openIntent = Intent(context, WearSignInActivity::class.java)
            val contentPending = PendingIntent.getActivity(
                context,
                notificationId,
                openIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val notification = NotificationCompat.Builder(context, CHANNEL_PARTNER_HELP)
                .setSmallIcon(R.drawable.ic_launcher_wear)
                .setContentTitle(title)
                .setContentText(body)
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setAutoCancel(true)
                .setContentIntent(contentPending)
                .build()

            NotificationManagerCompat.from(context).notify(notificationId, notification)
        }
    }
}
