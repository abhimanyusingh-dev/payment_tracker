package com.example.payment_tracker

import android.app.Activity
import android.app.Instrumentation
import android.app.Notification
import android.graphics.Bitmap
import android.os.Bundle
import android.os.Process
import android.service.notification.StatusBarNotification
import im.zoe.labs.flutter_notification_listener.NotificationEvent
import io.flutter.plugin.common.StandardMessageCodec

/** No notifications are posted and no transactions are submitted by this test. */
class PhonePeMetadataInstrumentation : Instrumentation() {
    override fun onCreate(arguments: Bundle?) {
        super.onCreate(arguments)
        start()
    }

    override fun onStart() {
        val results = Bundle()
        try {
            checkSnapshots()
            results.putString("stream", "PhonePe native snapshot checks passed; no notifications posted.\n")
            finish(Activity.RESULT_OK, results)
        } catch (error: Throwable) {
            results.putString("stream", error.stackTraceToString())
            finish(Activity.RESULT_CANCELED, results)
        }
    }

    @Suppress("DEPRECATION", "UNCHECKED_CAST")
    private fun checkSnapshots() {
        val extras = Bundle().apply {
            putString("providerEventId", "payment-a")
            putParcelableArray("android.messages", arrayOf(Bundle().apply {
                putLong("time", 1796966070000L)
                putCharSequence("sender", "Dipak Ram")
                putCharSequence("text", "sent ₹360 to you.")
            }))
            putBundle("nested", Bundle().apply { putString("transactionRef", "ref-a") })
            putByteArray("binary", byteArrayOf(1, 2, 3))
            putParcelable("image", Bitmap.createBitmap(2, 2, Bitmap.Config.ARGB_8888))
        }
        val n = Notification.Builder(targetContext, "diagnostic-test")
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle("Dipak Ram: Dipak Ram")
            .setContentText("sent ₹360 to you.")
            .setWhen(1796966083000L)
            .addExtras(extras).build()
        fun event(pkg: String, posted: Long) = NotificationEvent(targetContext,
            StatusBarNotification(pkg, pkg, 7, "receipt", Process.myUid(), 0, 0, n,
                Process.myUserHandle(), posted)).data
        val first = event("com.phonepe.app", 1796966083464L)
        n.extras.putString("providerEventId", "payment-b")
        n.extras.getBundle("nested")!!.putString("transactionRef", "ref-b")
        val second = event("com.phonepe.app", 1796966083465L)
        val one = first["phonepeMetadata"] as Map<String, Any?>
        val two = second["phonepeMetadata"] as Map<String, Any?>
        val oneNotification = one["notification"] as Map<String, Any?>
        val oneExtras = oneNotification["extras"] as Map<String, Any?>
        check(first["_id"] == second["_id"])
        check(first["timestamp"] == 1796966083464L)
        check(second["timestamp"] == 1796966083465L)
        check(one["captureId"] != two["captureId"])
        check(oneNotification["when"] == 1796966083000L)
        check(oneExtras["providerEventId"] == "payment-a")
        check((oneExtras["nested"] as Map<*, *>)["transactionRef"] == "ref-a")
        check(((two["notification"] as Map<*, *>)["extras"] as Map<*, *>)["providerEventId"] == "payment-b")
        check((oneExtras["image"] as Map<*, *>)["omitted"] == "image_pixels")
        check((oneExtras["binary"] as Map<*, *>)["length"] == 3)
        check(one["tag"] == "receipt")
        check(first["tag"] == "receipt")
        check(first["captureId"] != second["captureId"])
        val messages = first["receiptMessages"] as List<Map<String, Any?>>
        check(messages.single()["time"] == 1796966070000L)
        check(messages.single()["sender"] == "Dipak Ram")
        check(messages.single()["text"] == "sent ₹360 to you.")
        check(first["receiptMessages"] == second["receiptMessages"])
        check(!event("com.whatsapp", 1796966083464L).containsKey("phonepeMetadata"))
        // This is the actual codec used by the plugin method channel.
        check(StandardMessageCodec.INSTANCE.encodeMessage(first) != null)
        check(StandardMessageCodec.INSTANCE.encodeMessage(second) != null)
    }
}
