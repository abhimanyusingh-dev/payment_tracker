package im.zoe.labs.flutter_notification_listener

import android.app.PendingIntent
import android.app.Person
import android.graphics.Bitmap
import android.graphics.drawable.Icon
import android.os.Build
import android.os.Bundle
import android.service.notification.StatusBarNotification
import java.lang.reflect.Array as ReflectArray
import java.security.MessageDigest
import java.util.UUID

/** Diagnostic-only, codec-safe snapshot; never read back from eventsCache. */
internal object PhonePeMetadata {
    fun capture(sbn: StatusBarNotification): Map<String, Any?> = try {
        val n = sbn.notification
        val snapshot = linkedMapOf<String, Any?>(
            "schemaVersion" to 1,
            "captureId" to UUID.randomUUID().toString(),
            "capturedAtMs" to System.currentTimeMillis(),
            "elapsedRealtimeNanos" to android.os.SystemClock.elapsedRealtimeNanos(),
            "sdkInt" to Build.VERSION.SDK_INT,
            "deviceManufacturer" to Build.MANUFACTURER,
            "deviceModel" to Build.MODEL,
            "packageName" to sbn.packageName,
            "key" to sbn.key,
            "id" to sbn.id,
            "tag" to sbn.tag,
            "uid" to sbn.uid,
            "user" to sbn.user.toString(),
            "postTime" to sbn.postTime,
            "groupKey" to sbn.groupKey,
            "isOngoing" to sbn.isOngoing,
            "isClearable" to sbn.isClearable,
            "notification" to linkedMapOf(
                "when" to n.`when`,
                "flags" to n.flags,
                "category" to n.category,
                "group" to n.group,
                "sortKey" to n.sortKey,
                "number" to n.number,
                "visibility" to n.visibility,
                "priority" to n.priority,
                "tickerText" to safe(n.tickerText),
                "extras" to safe(n.extras),
                "contentIntent" to safe(n.contentIntent),
                "deleteIntent" to safe(n.deleteIntent),
                "fullScreenIntent" to safe(n.fullScreenIntent),
                "actions" to n.actions?.map { action -> linkedMapOf(
                    "title" to safe(action.title),
                    "extras" to safe(action.extras),
                    "intent" to safe(action.actionIntent),
                    "remoteInputs" to action.remoteInputs?.map { input -> linkedMapOf(
                        "resultKey" to input.resultKey,
                        "label" to safe(input.label),
                        "choices" to safe(input.choices),
                        "extras" to safe(input.extras)
                    ) }
                ) }
            )
        )
        @Suppress("UNCHECKED_CAST")
        val notification = snapshot["notification"] as MutableMap<String, Any?>
        if (Build.VERSION.SDK_INT >= 26) {
            notification["channelId"] = n.channelId
            notification["shortcutId"] = n.shortcutId
            notification["timeoutAfter"] = n.timeoutAfter
        }
        if (Build.VERSION.SDK_INT >= 29) notification["locusId"] = n.locusId?.id
        snapshot
    } catch (error: Exception) {
        mapOf("schemaVersion" to 1, "captureError" to error.javaClass.name)
    }

    private fun safe(value: Any?, depth: Int = 0): Any? = try {
        when {
            value == null -> null
            depth > 12 -> mapOf("omitted" to "depth_limit", "type" to value.javaClass.name)
            value is CharSequence -> if (value.length <= 65536) value.toString() else
                mapOf("value" to value.take(65536).toString(), "truncated" to true, "length" to value.length)
            value is Boolean || value is Byte || value is Short || value is Int || value is Long -> value
            value is Number -> value.toDouble().takeIf { it.isFinite() } ?: value.toString()
            value is Bundle -> value.keySet().sorted().associateWith { key ->
                try { safe(value.get(key), depth + 1) } catch (error: Exception) {
                    mapOf("readError" to error.javaClass.name)
                }
            }
            value is ByteArray -> mapOf("type" to "byte[]", "length" to value.size,
                "sha256" to MessageDigest.getInstance("SHA-256").digest(value).joinToString("") { "%02x".format(it) })
            value is Bitmap -> mapOf("type" to "Bitmap", "width" to value.width,
                "height" to value.height, "byteCount" to value.byteCount, "omitted" to "image_pixels")
            value is PendingIntent -> mapOf("type" to "PendingIntent", "creatorPackage" to value.creatorPackage,
                "creatorUid" to value.creatorUid)
            Build.VERSION.SDK_INT >= 28 && value is Person -> mapOf("type" to "Person",
                "name" to safe(value.name), "key" to value.key, "uri" to value.uri,
                "isBot" to value.isBot, "isImportant" to value.isImportant)
            value is Icon -> mapOf("type" to "Icon", "description" to value.toString(), "omitted" to "image_pixels")
            value is Iterable<*> -> value.map { safe(it, depth + 1) }
            value.javaClass.isArray -> (0 until ReflectArray.getLength(value)).map { safe(ReflectArray.get(value, it), depth + 1) }
            else -> mapOf("type" to value.javaClass.name, "description" to safe(value.toString(), depth + 1),
                "representation" to "string_only")
        }
    } catch (error: Exception) {
        mapOf("readError" to error.javaClass.name, "type" to value?.javaClass?.name)
    }
}
