package com.dailypostbox.daily_postbox

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Sees every FCM message next to the Firebase plugin, so the home screen
 * widget follows new mail while the app is not running. It only reads the
 * unread count (and, if the user allowed mail on the widget, the alert's
 * sender and subject); the Firebase plugin still shows the notification.
 */
class PushWidgetReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val extras = intent.extras ?: return
        val unread = extras.getString("unread")?.toIntOrNull() ?: return
        val line = if (extras.getString("preview") == "1" && MailWidgetProvider.showsMail(context)) {
            val from = extras.getString("gcm.notification.title") ?: extras.getString("gcm.n.title")
            val subject = extras.getString("gcm.notification.body") ?: extras.getString("gcm.n.body")
            if (from != null && subject != null) {
                WidgetMail(
                    "$from: $subject",
                    extras.getString("accountId").orEmpty(),
                    extras.getString("providerMessageId").orEmpty()
                )
            } else {
                null
            }
        } else {
            null
        }
        MailWidgetProvider.saveFromPush(context, unread, line)
    }
}
