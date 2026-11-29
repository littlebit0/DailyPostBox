package com.dailypostbox.daily_postbox

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dailypostbox/badge")
            .setMethodCallHandler { call, result ->
                if (call.method != "updateWidget") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val unread = call.argument<Int>("unread") ?: 0
                val recent = call.argument<List<String>>("recent") ?: emptyList()
                MailWidgetProvider.save(applicationContext, unread, recent)
                result.success(null)
            }
    }
}
