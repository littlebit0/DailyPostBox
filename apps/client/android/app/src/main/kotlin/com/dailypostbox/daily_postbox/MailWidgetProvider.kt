package com.dailypostbox.daily_postbox

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.view.View
import android.widget.RemoteViews
import org.json.JSONArray
import org.json.JSONObject

/** One widget row: "sender: subject" and the message a tap on it opens. */
data class WidgetMail(val line: String, val accountId: String, val messageId: String)

/** Home screen widget: unread count and, if the user allowed it, recent mail. */
class MailWidgetProvider : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val unread = prefs.getInt(KEY_UNREAD, 0)
        val recent = decode(prefs.getString(KEY_RECENT, null))
        val open = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        for (id in ids) {
            val views = RemoteViews(context.packageName, R.layout.mail_widget)
            views.setTextViewText(
                R.id.widget_unread,
                context.getString(R.string.widget_unread, unread)
            )
            ROWS.forEachIndexed { index, row ->
                val mail = recent.getOrNull(index)
                views.setViewVisibility(row, if (mail == null) View.GONE else View.VISIBLE)
                if (mail == null) return@forEachIndexed
                views.setTextViewText(row, mail.line)
                views.setOnClickPendingIntent(row, openMessage(context, index, mail) ?: open)
            }
            views.setOnClickPendingIntent(R.id.widget_root, open)
            manager.updateAppWidget(id, views)
        }
    }

    companion object {
        private const val PREFS = "dailypostbox_widget"
        private const val KEY_UNREAD = "unread"
        // JSON rows; the earlier plain-text "recent" key is no longer read.
        private const val KEY_RECENT = "recent_rows"
        private val ROWS = listOf(R.id.widget_recent_0, R.id.widget_recent_1, R.id.widget_recent_2)

        const val ACTION_OPEN_MESSAGE = "com.dailypostbox.OPEN_MESSAGE"
        const val EXTRA_ACCOUNT_ID = "widgetAccountId"
        const val EXTRA_MESSAGE_ID = "widgetMessageId"

        private fun openMessage(context: Context, index: Int, mail: WidgetMail): PendingIntent? {
            if (mail.accountId.isEmpty() || mail.messageId.isEmpty()) return null
            val intent = Intent(context, MainActivity::class.java)
                .setAction(ACTION_OPEN_MESSAGE)
                .putExtra(EXTRA_ACCOUNT_ID, mail.accountId)
                .putExtra(EXTRA_MESSAGE_ID, mail.messageId)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            // A request code per row keeps each row's extras apart.
            return PendingIntent.getActivity(
                context,
                index + 1,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
        }

        private fun decode(json: String?): List<WidgetMail> {
            if (json.isNullOrEmpty()) return emptyList()
            return try {
                val rows = JSONArray(json)
                (0 until rows.length()).map { i ->
                    val row = rows.getJSONObject(i)
                    WidgetMail(
                        row.optString("line"),
                        row.optString("accountId"),
                        row.optString("providerMessageId")
                    )
                }
            } catch (_: Exception) {
                emptyList()
            }
        }

        /** The app's "show recent mail in the widget" choice (Dart shared_preferences). */
        fun showsMail(context: Context): Boolean =
            context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                .getBoolean("flutter.widget_shows_mail", false)

        /**
         * A push arrived while the app may not be running: the server's
         * unread count and only the new mail (when the user allowed mail on
         * the widget). Earlier lines are dropped: they may have been read
         * or deleted elsewhere since; the app restores the full list.
         */
        fun saveFromPush(context: Context, unread: Int, newMail: WidgetMail?) {
            val recent = if (unread > 0 && newMail != null && showsMail(context)) {
                listOf(newMail)
            } else {
                emptyList()
            }
            save(context, unread, recent)
        }

        /** Stores what the widget shows and redraws every placed widget. */
        fun save(context: Context, unread: Int, recent: List<WidgetMail>) {
            val rows = JSONArray()
            for (mail in recent) {
                rows.put(
                    JSONObject()
                        .put("line", mail.line)
                        .put("accountId", mail.accountId)
                        .put("providerMessageId", mail.messageId)
                )
            }
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                .putInt(KEY_UNREAD, unread)
                .putString(KEY_RECENT, rows.toString())
                .remove("recent")
                .apply()
            val manager = AppWidgetManager.getInstance(context)
            val ids = manager.getAppWidgetIds(ComponentName(context, MailWidgetProvider::class.java))
            if (ids.isNotEmpty()) MailWidgetProvider().onUpdate(context, manager, ids)
        }
    }
}
