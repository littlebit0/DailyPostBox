package com.dailypostbox.daily_postbox

import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pushChannel: MethodChannel? = null
    // A widget row tap that launched the app before Dart listened; Dart takes it once.
    private var launchMessage: Map<String, String>? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        launchMessage = takeWidgetMessage(intent)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dailypostbox/badge")
            .setMethodCallHandler { call, result ->
                if (call.method != "updateWidget") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val unread = call.argument<Int>("unread") ?: 0
                val recent = call.argument<List<Map<String, String>>>("recent").orEmpty().map {
                    WidgetMail(
                        it["line"].orEmpty(),
                        it["accountId"].orEmpty(),
                        it["providerMessageId"].orEmpty()
                    )
                }
                MailWidgetProvider.save(applicationContext, unread, recent)
                result.success(null)
            }
        // Same channel and calls as the iOS/macOS notification taps.
        pushChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dailypostbox/push")
            .also {
                it.setMethodCallHandler { call, result ->
                    if (call.method != "takeLaunchMessage") {
                        result.notImplemented()
                        return@setMethodCallHandler
                    }
                    result.success(launchMessage)
                    launchMessage = null
                }
            }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        val message = takeWidgetMessage(intent) ?: return
        // Kept for a Dart side not listening yet; opening twice is deduplicated.
        launchMessage = message
        pushChannel?.invokeMethod("openMessage", message)
    }

    /** The message a widget row asks to open; cleared so a recreated activity does not reopen it. */
    private fun takeWidgetMessage(intent: Intent?): Map<String, String>? {
        if (intent?.action != MailWidgetProvider.ACTION_OPEN_MESSAGE) return null
        val accountId = intent.getStringExtra(MailWidgetProvider.EXTRA_ACCOUNT_ID)
        val messageId = intent.getStringExtra(MailWidgetProvider.EXTRA_MESSAGE_ID)
        intent.action = null
        if (accountId.isNullOrEmpty() || messageId.isNullOrEmpty()) return null
        return mapOf("accountId" to accountId, "providerMessageId" to messageId)
    }
}
