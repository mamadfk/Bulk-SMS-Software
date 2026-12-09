package com.example.excel_sms

import android.Manifest
import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.telephony.SmsManager
import android.telephony.SubscriptionManager
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterActivity() {
    private val channelName = "com.example.excel_sms/sms"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getSimCards" -> getSimCards(result)
                    "sendSms" -> {
                        val phone = call.argument<String>("phone")
                        val message = call.argument<String>("message")
                        val subscriptionId = call.argument<Int>("subscriptionId")

                        if (phone.isNullOrBlank() || message.isNullOrBlank()) {
                            result.error("INVALID_ARGS", "شماره یا متن پیامک خالی است", null)
                        } else {
                            sendSms(phone, message, subscriptionId, result)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun getSimCards(result: MethodChannel.Result) {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.READ_PHONE_STATE)
            != PackageManager.PERMISSION_GRANTED
        ) {
            result.error("PERMISSION_DENIED", "دسترسی READ_PHONE_STATE داده نشده است", null)
            return
        }

        try {
            val subscriptionManager =
                getSystemService(Context.TELEPHONY_SUBSCRIPTION_SERVICE) as SubscriptionManager
            val infoList = subscriptionManager.activeSubscriptionInfoList ?: emptyList()

            val sims = infoList.map { info ->
                mapOf(
                    "subscriptionId" to info.subscriptionId,
                    "slotIndex" to (info.simSlotIndex + 1),
                    "displayName" to (info.displayName?.toString() ?: "سیم‌کارت"),
                    "carrierName" to (info.carrierName?.toString() ?: "")
                )
            }
            result.success(sims)
        } catch (e: Exception) {
            result.error("SIM_ERROR", e.localizedMessage, null)
        }
    }

    private fun sendSms(
        phone: String,
        message: String,
        subscriptionId: Int?,
        result: MethodChannel.Result
    ) {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.SEND_SMS)
            != PackageManager.PERMISSION_GRANTED
        ) {
            result.error("PERMISSION_DENIED", "دسترسی SEND_SMS داده نشده است", null)
            return
        }

        try {
            val smsManager: SmsManager = if (subscriptionId != null && subscriptionId != -1) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    getSystemService(SmsManager::class.java).createForSubscriptionId(subscriptionId)
                } else {
                    @Suppress("DEPRECATION")
                    SmsManager.getSmsManagerForSubscriptionId(subscriptionId)
                }
            } else {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    getSystemService(SmsManager::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    SmsManager.getDefault()
                }
            }

            val parts = smsManager.divideMessage(message)
            if (parts.isNullOrEmpty()) {
                result.error("EMPTY_MESSAGE", "متن پیامک نامعتبر است", null)
                return
            }

            val action = "SMS_SENT_${System.nanoTime()}"
            val isFinished = AtomicBoolean(false)
            val totalParts = parts.size
            var completedParts = 0
            var hasError = false

            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    if (resultCode != Activity.RESULT_OK) {
                        hasError = true
                    }
                    completedParts++
                    if (completedParts >= totalParts) {
                        if (isFinished.compareAndSet(false, true)) {
                            try {
                                unregisterReceiver(this)
                            } catch (_: Exception) {
                            }

                            if (hasError) {
                                result.error("SEND_FAILED", "ارسال پیامک توسط شبکه با خطا مواجه شد", null)
                            } else {
                                result.success(true)
                            }
                        }
                    }
                }
            }

            ContextCompat.registerReceiver(
                this,
                receiver,
                IntentFilter(action),
                ContextCompat.RECEIVER_NOT_EXPORTED
            )

            Handler(Looper.getMainLooper()).postDelayed({
                if (isFinished.compareAndSet(false, true)) {
                    try {
                        unregisterReceiver(receiver)
                    } catch (_: Exception) {
                    }
                    result.error("TIMEOUT", "پاسخی از سرویس پیامک دریافت نشد", null)
                }
            }, 30000)

            val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            val sentIntents = ArrayList<PendingIntent>(totalParts)
            val baseRequestCode = (System.currentTimeMillis() % 100000).toInt()

            for (i in 0 until totalParts) {
                val intent = Intent(action).apply { setPackage(packageName) }
                sentIntents.add(PendingIntent.getBroadcast(this, baseRequestCode + i, intent, flags))
            }

            smsManager.sendMultipartTextMessage(phone, null, parts, sentIntents, null)
        } catch (e: Exception) {
            result.error("SMS_EXCEPTION", e.localizedMessage, null)
        }
    }
}