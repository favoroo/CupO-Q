package com.github.catvod.crawler

import android.content.Context
import okhttp3.Dns

/**
 * Minimal host shim for FongMi / TVBox `.jar` (`csp_*`) spiders.
 *
 * The dex bundles shipped inside TVBox / FongMi subscription configs do **not**
 * contain this class — they only *reference* it as their superclass. The
 * referenced member set (extracted from the 肥猫 dex) is exactly:
 *
 *  - `<init>()V`
 *  - `init(Landroid/content/Context;)V`
 *  - `init(Landroid/content/Context;Ljava/lang/String;)V`
 *  - `categoryContent(Ljava/lang/String;Ljava/lang/String;ZLjava/util/HashMap;)Ljava/lang/String;`
 *  - `safeDns()Lokhttp3/Dns;`
 *
 * Concrete spiders override the lifecycle methods they need (`homeContent`,
 * `homeVideoContent`, `detailContent`, `searchContent`, `playerContent`, …), so
 * this base only has to exist with compatible signatures. It is intentionally a
 * self-written shim — no third-party source is copied here.
 */
open class Spider {
    @Volatile
    protected var context: Context? = null

    @Volatile
    protected var ext: String = ""

    open fun init(context: Context?) {
        this.context = context
    }

    open fun init(context: Context?, extend: String?) {
        this.context = context
        this.ext = extend ?: ""
    }

    /** Host-provided DNS used by spiders that opt into custom resolution. */
    open fun safeDns(): Dns = Dns.SYSTEM

    // ---------------------------------------------------------------------
    // Lifecycle entry points. Concrete spiders override these; the defaults
    // return empty TVBox payloads so a spider that does not implement a given
    // method cannot crash the host.
    // ---------------------------------------------------------------------

    @Throws(Exception::class)
    open fun homeContent(filter: Boolean): String = EMPTY_HOME

    @Throws(Exception::class)
    open fun homeVideoContent(): String = EMPTY_LIST

    @Throws(Exception::class)
    open fun categoryContent(
        tid: String?,
        pg: String?,
        filter: Boolean,
        extend: HashMap<String, String>?,
    ): String = EMPTY_LIST

    @Throws(Exception::class)
    open fun detailContent(ids: List<String>?): String = EMPTY_LIST

    @Throws(Exception::class)
    open fun searchContent(key: String?, quick: Boolean): String = EMPTY_LIST

    @Throws(Exception::class)
    open fun playerContent(flag: String?, id: String?, vipFlags: List<String>?): String =
        EMPTY_PLAYER

    companion object {
        private const val EMPTY_LIST = "{\"list\":[]}"
        private const val EMPTY_HOME = "{\"class\":[],\"list\":[]}"
        private const val EMPTY_PLAYER = "{}"
    }
}
