package com.github.catvod.crawler

import android.util.Log

/**
 * Minimal host shim for `com.github.catvod.crawler.SpiderDebug`, referenced by
 * FongMi / TVBox `.jar` spiders for logging. The dex only references
 * `log(String)` and `log(Throwable)`.
 */
object SpiderDebug {
    private const val TAG = "CupoCatVodSpider"

    @JvmStatic
    fun log(msg: String?) {
        Log.d(TAG, msg ?: "")
    }

    @JvmStatic
    fun log(throwable: Throwable?) {
        Log.w(TAG, throwable?.message ?: "", throwable)
    }
}
