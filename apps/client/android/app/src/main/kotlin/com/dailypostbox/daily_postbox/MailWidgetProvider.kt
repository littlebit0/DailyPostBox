package com.dailypostbox.daily_postbox

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.view.View
import android.widget.RemoteViews

/** Home screen widget: unread count and, if the user allowed it, recent mail. */
class MailWidgetProvider : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val unread = prefs.getInt(KEY_UNREAD, 0)
        val recent = prefs.getString(KEY_RECENT, "") ?: ""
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
            views.setTextViewText(R.id.widget_recent, recent)
            views.setViewVisibility(
                R.id.widget_recent,
                if (recent.isEmpty()) View.GONE else View.VISIBLE
            )
            views.setOnClickPendingIntent(R.id.widget_root, open)
            manager.updateAppWidget(id, views)
        }
    }

    companion object {
        private const val PREFS = "dailypostbox_widget"
        private const val KEY_UNREAD = "unread"
        private const val KEY_RECENT = "recent"

        private const val MAX_RECENT = 3

        /** The app's "show recent mail in the widget" choice (Dart shared_preferences). */
        fun showsMail(context: Context): Boolean =
            context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
                .getBoolean("flutter.widget_shows_mail", false)

        /**
         * A push arrived while the app may not be running: the server's
         * unread count, and the new mail on top of the recent lines (only
         * when the user allowed mail on the widget).
         */
        fun saveFromPush(context: Context, unread: Int, newLine: String?) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val kept = (prefs.getString(KEY_RECENT, "") ?: "")
                .split("\n").filter { it.isNotEmpty() }
            val recent = when {
                unread == 0 || !showsMail(context) -> emptyList()
                newLine != null -> (listOf(newLine) + kept).take(MAX_RECENT)
                else -> kept
            }
            save(context, unread, recent)
        }

        /** Stores what the widget shows and redraws every placed widget. */
        fun save(context: Context, unread: Int, recent: List<String>) {
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                .putInt(KEY_UNREAD, unread)
                .putString(KEY_RECENT, recent.joinToString("\n"))
                .apply()
            val manager = AppWidgetManager.getInstance(context)
            val ids = manager.getAppWidgetIds(ComponentName(context, MailWidgetProvider::class.java))
            if (ids.isNotEmpty()) MailWidgetProvider().onUpdate(context, manager, ids)
        }
    }
}
