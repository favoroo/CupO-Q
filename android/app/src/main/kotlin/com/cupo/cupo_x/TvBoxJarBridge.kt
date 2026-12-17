package com.cupo.cupo_x

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import dalvik.system.DexClassLoader
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.lang.reflect.Method
import java.lang.reflect.Modifier
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

/**
 * POC bridge that runs TVBox / FongMi `.jar` (`csp_*`) spiders on Android.
 *
 * A subscription config carries a top-level `spider` URL whose payload is a ZIP
 * containing `classes.dex` with hundreds of `com.github.catvod.spider.*` classes.
 * Those classes extend the host-provided `com.github.catvod.crawler.Spider` and
 * use OkHttp 3 + Gson; the dex itself does not bundle them.
 *
 * Channel: `com.cupo.x/tvbox_jar`
 *  - `isSupported`                       -> true
 *  - `loadJar` { path }                  -> { loaded, classCount }
 *  - `createSpider` { className, ext }   -> { sessionId }
 *  - `invoke` { sessionId, method, args } -> { result } | error envelope
 *  - `disposeSpider` { sessionId }        -> true
 *  - `disposeAll`                        -> true
 *
 * All spider calls run on a bounded background pool; a spider that never returns
 * cannot block the platform thread. Sessions are cached per `className|ext`.
 */
class TvBoxJarBridge(
    private val context: Context,
) {
    companion object {
        private const val TAG = "CupoTVBoxJar"
        const val CHANNEL_NAME = "com.cupo.x/tvbox_jar"
        private const val SPIDER_PACKAGE = "com.github.catvod.spider."
        private const val CALL_TIMEOUT_SECONDS = 20L
        private const val MAX_JAR_BYTES = 30L * 1024 * 1024
    }

    private val pool = Executors.newFixedThreadPool(4) { r ->
        Thread(r, "cupo-tvbox-jar").apply { isDaemon = true }
    }

    private val lock = Any()
    private var classLoader: DexClassLoader? = null
    private var loadedJarPath: String = ""

    private val sessions = ConcurrentHashMap<String, SpiderSession>()
    private val sessionSeq = AtomicLong(0)

    private data class SpiderSession(
        val id: String,
        val className: String,
        val ext: String,
        val instance: Any,
        val methods: Map<String, List<Method>>,
        val callLock: Any = Any(),
    )

    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }

    fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isSupported" -> result.success(true)
            "loadJar" -> {
                val path = (call.argument<String>("path") ?: "").trim()
                pool.execute {
                    try {
                        val count = loadJar(path)
                        reply(result) { mapOf("loaded" to true, "classCount" to count) }
                    } catch (t: Throwable) {
                        replyError(result, "loadJar", t)
                    }
                }
            }
            "createSpider" -> {
                val className = (call.argument<String>("className") ?: "").trim()
                val ext = call.argument<String>("ext") ?: ""
                pool.execute {
                    try {
                        val session = createSpider(className, ext)
                        reply(result) { mapOf("sessionId" to session.id) }
                    } catch (t: Throwable) {
                        replyError(result, "createSpider", t)
                    }
                }
            }
            "invoke" -> {
                val sessionId = (call.argument<String>("sessionId") ?: "").trim()
                val method = (call.argument<String>("method") ?: "").trim()
                val args = call.argument<List<Any?>>("args") ?: emptyList()
                pool.execute {
                    try {
                        val value = invoke(sessionId, method, args)
                        reply(result) { mapOf("result" to value) }
                    } catch (t: Throwable) {
                        replyError(result, "invoke:$method", t)
                    }
                }
            }
            "disposeSpider" -> {
                val sessionId = (call.argument<String>("sessionId") ?: "").trim()
                sessions.remove(sessionId)
                result.success(true)
            }
            "disposeAll" -> {
                sessions.clear()
                result.success(true)
            }
            // POC self-check: runs the full TVBox lifecycle for one spider and
            // reports per-step success so go/no-go can be judged from one call.
            "selfCheck" -> {
                val className = (call.argument<String>("className") ?: "").trim()
                val ext = call.argument<String>("ext") ?: ""
                pool.execute {
                    try {
                        result.success(selfCheck(className, ext))
                    } catch (t: Throwable) {
                        replyError(result, "selfCheck", t)
                    }
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun reply(result: MethodChannel.Result, body: () -> Map<String, Any?>) {
        // MethodChannel replies must be posted back to the platform thread.
        mainHandler.post {
            try {
                result.success(body())
            } catch (t: Throwable) {
                Log.w(TAG, "reply failure: ${t.message}", t)
            }
        }
    }

    private fun replyError(result: MethodChannel.Result, where: String, t: Throwable) {
        Log.w(TAG, "bridge failure in $where: ${t.message}", t)
        val details = mapOf(
            "where" to where,
            "type" to t.javaClass.name,
            "message" to (t.message ?: ""),
            "cause" to (t.cause?.javaClass?.name ?: ""),
        )
        reply(result) { mapOf("error" to details) }
    }

    private fun loadJar(rawPath: String): Int {
        require(rawPath.isNotEmpty()) { "jar path is empty" }
        val file = File(rawPath)
        require(file.isFile) { "jar not found: $rawPath" }
        require(file.length() <= MAX_JAR_BYTES) {
            "jar too large: ${file.length()} bytes (limit $MAX_JAR_BYTES)"
        }
        // Android 14+ (ART) refuses to load a writable dex/jar:
        // "Writable dex file '...' is not allowed". The loader enforces the
        // check on the container file itself, so flip off the write bit before
        // handing the path to DexClassLoader.
        if (file.canWrite() && !file.setReadOnly()) {
            throw SecurityException(
                "Unable to mark TVBox spider jar read-only: ${file.absolutePath}",
            )
        }
        synchronized(lock) {
            if (loadedJarPath == file.absolutePath && classLoader != null) {
                return countSpiderClasses(file.absolutePath)
            }
            val dexDir = File(context.codeCacheDir, "cupo_tvbox_dex").apply { mkdirs() }
            val loader = DexClassLoader(
                file.absolutePath,
                dexDir.absolutePath,
                null,
                context.classLoader,
            )
            classLoader = loader
            loadedJarPath = file.absolutePath
            val count = countSpiderClasses(file.absolutePath)
            Log.i(TAG, "loaded ${file.name} (${file.length()} bytes), $count spider classes")
            return count
        }
    }

    /** Enumerates the dex entries so the POC can report how many spiders loaded. */
    private fun countSpiderClasses(jarPath: String): Int {
        return try {
            val dexFile = dalvik.system.DexFile(jarPath)
            try {
                var count = 0
                val entries = dexFile.entries()
                while (entries.hasMoreElements()) {
                    if (entries.nextElement().startsWith(SPIDER_PACKAGE)) count++
                }
                count
            } finally {
                try {
                    dexFile.close()
                } catch (_: Throwable) {
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "unable to enumerate dex entries: ${t.message}")
            0
        }
    }

    private fun requireLoader(): DexClassLoader =
        classLoader ?: throw IllegalStateException("jar not loaded yet; call loadJar first")

    private fun createSpider(rawClassName: String, ext: String): SpiderSession {
        require(rawClassName.isNotEmpty()) { "className is empty" }
        val fqcn = if (rawClassName.startsWith("com.github.catvod.spider.")) {
            rawClassName
        } else {
            SPIDER_PACKAGE + rawClassName.removePrefix("csp_")
        }
        val cacheKey = "$fqcn|$ext"
        sessions[cacheKey]?.let { return it }

        val loader = requireLoader()
        val clazz = Class.forName(fqcn, true, loader)
        val ctor = clazz.getDeclaredConstructor().apply { isAccessible = true }
        val instance = ctor.newInstance()

        // Collect callable lifecycle methods by name. Overloads are kept so
        // e.g. init(Context) / init(Context, String) or the 2-/3-arg
        // searchContent forms can be chosen by argument count at invoke time.
        val methodMap = HashMap<String, MutableList<Method>>()
        for (m in clazz.methods) {
            if (Modifier.isStatic(m.modifiers)) continue
            methodMap.getOrPut(m.name) { ArrayList() }.add(m)
        }

        val session = SpiderSession(
            id = "jar_${sessionSeq.incrementAndGet()}",
            className = fqcn,
            ext = ext,
            instance = instance,
            methods = methodMap,
        )
        sessions[session.id] = session

        // TVBox contract: init(Context, ext) before any other call.
        val initOverloads = session.methods["init"].orEmpty()
        val initTwo = initOverloads.firstOrNull { it.parameterTypes.size == 2 }
        val initOne = initOverloads.firstOrNull { it.parameterTypes.size == 1 }
        when {
            initTwo != null -> initTwo.invoke(instance, context, ext)
            initOne != null -> initOne.invoke(instance, context)
        }
        return session
    }

    private fun invoke(sessionId: String, methodName: String, rawArgs: List<Any?>): Any? {
        val session = sessions[sessionId]
            ?: throw IllegalStateException("unknown sessionId: $sessionId")
        val overloads = session.methods[methodName]
            ?: throw NoSuchMethodException("${session.className}.$methodName")
        val matching = overloads.filter { it.parameterTypes.size == rawArgs.size }
        if (matching.isEmpty()) {
            throw NoSuchMethodException(
                "${session.className}.$methodName/${rawArgs.size}",
            )
        }
        // Prefer a candidate whose parameter types accept the arguments; the
        // common case has a single arity-compatible overload.
        val method = matching.firstOrNull { accepts(it, rawArgs) } ?: matching.first()

        val coerced = coerceArgs(method, rawArgs)
        synchronized(session.callLock) {
            val executor = Executors.newSingleThreadExecutor { r ->
                Thread(r, "cupo-tvbox-call").apply { isDaemon = true }
            }
            try {
                val future = executor.submit<Any?> { method.invoke(session.instance, *coerced) }
                val raw = future.get(CALL_TIMEOUT_SECONDS, TimeUnit.SECONDS)
                return normalize(raw)
            } finally {
                executor.shutdownNow()
            }
        }
    }

    /** Loose pre-check used to pick between arity-compatible overloads. */
    private fun accepts(method: Method, rawArgs: List<Any?>): Boolean {
        val types = method.parameterTypes
        for (i in types.indices) {
            val value = rawArgs.getOrNull(i) ?: continue
            val type = types[i]
            val ok = when (type) {
                Boolean::class.javaPrimitiveType, Int::class.javaPrimitiveType,
                Long::class.javaPrimitiveType -> value is Boolean || value is Number || value is String
                HashMap::class.java -> value is Map<*, *>
                List::class.java, ArrayList::class.java -> value is List<*> || value is String
                String::class.java -> true
                else -> type.isInstance(value)
            }
            if (!ok) return false
        }
        return true
    }

    /** Maps Dart-friendly values onto the reflected parameter types. */
    private fun coerceArgs(method: Method, rawArgs: List<Any?>): Array<Any?> {
        val types = method.parameterTypes
        val out = arrayOfNulls<Any?>(types.size)
        for (i in types.indices) {
            val value = rawArgs.getOrNull(i)
            val type = types[i]
            out[i] = when {
                value == null -> null
                type == Boolean::class.javaPrimitiveType -> when (value) {
                    is Boolean -> value
                    is Number -> value.toInt() != 0
                    is String -> value == "true" || value == "1"
                    else -> false
                }
                type == Int::class.javaPrimitiveType -> when (value) {
                    is Number -> value.toInt()
                    is String -> value.toIntOrNull() ?: 0
                    else -> 0
                }
                type == Long::class.javaPrimitiveType -> when (value) {
                    is Number -> value.toLong()
                    is String -> value.toLongOrNull() ?: 0L
                    else -> 0L
                }
                type == HashMap::class.java -> {
                    if (value is Map<*, *>) {
                        HashMap<String, String>().apply {
                            value.forEach { (k, v) ->
                                if (k != null) put(k.toString(), v?.toString() ?: "")
                            }
                        }
                    } else {
                        HashMap<String, String>()
                    }
                }
                type == List::class.java || type == ArrayList::class.java -> {
                    when (value) {
                        is List<*> -> ArrayList(value.map { it?.toString() ?: "" })
                        is String -> ArrayList(listOf(value))
                        else -> ArrayList<String>()
                    }
                }
                type == String::class.java -> value.toString()
                else -> value
            }
        }
        return out
    }

    /** Converts spider return values into JSON-safe MethodChannel payloads. */
    private fun normalize(raw: Any?): Any? = when (raw) {
        null -> null
        is String, is Boolean, is Int, is Long, is Double, is Float -> raw
        is JSONObject -> raw.toString()
        is JSONArray -> raw.toString()
        is Map<*, *>, is List<*> -> raw.toString()
        else -> raw.toString()
    }

    /**
     * Runs init -> homeContent -> categoryContent -> detailContent -> searchContent
     * -> playerContent for one spider, capturing per-step outcome. Used by the POC
     * to decide go/no-go without a full UI integration.
     */
    private fun selfCheck(rawClassName: String, ext: String): Map<String, Any?> {
        val session = createSpider(rawClassName, ext)
        val steps = LinkedHashMap<String, Any?>()

        fun step(label: String, method: String, args: List<Any?>): String? {
            return try {
                val value = invoke(session.id, method, args)
                val text = value?.toString() ?: ""
                steps[label] = if (text.length > 400) text.take(400) + "…" else text
                text
            } catch (t: Throwable) {
                steps[label] = "ERROR: ${t.javaClass.simpleName}: ${t.message}"
                null
            }
        }

        val home = step("home", "homeContent", listOf(true))
        var firstCategoryId: String? = null
        if (!home.isNullOrBlank()) {
            firstCategoryId = runCatching {
                val obj = JSONObject(home)
                val arr = obj.optJSONArray("class")
                if (arr != null && arr.length() > 0) {
                    arr.getJSONObject(0).optString("type_id", "")
                } else null
            }.getOrNull()
        }
        steps["firstCategoryId"] = firstCategoryId ?: ""

        if (!firstCategoryId.isNullOrBlank()) {
            step("category", "categoryContent", listOf(firstCategoryId, "1", false, emptyMap<String, String>()))
        } else {
            steps["category"] = "SKIPPED (no category id)"
        }

        val search = step("search", "searchContent", listOf("庆余年", false))
        var firstVodId: String? = null
        if (!search.isNullOrBlank()) {
            firstVodId = runCatching {
                val obj = JSONObject(search)
                val arr = obj.optJSONArray("list")
                if (arr != null && arr.length() > 0) {
                    arr.getJSONObject(0).optString("vod_id", "")
                } else null
            }.getOrNull()
        }
        steps["firstVodId"] = firstVodId ?: ""

        if (!firstVodId.isNullOrBlank()) {
            val detail = step("detail", "detailContent", listOf(listOf(firstVodId)))
            if (!detail.isNullOrBlank()) {
                runCatching {
                    val obj = JSONObject(detail)
                    val list = obj.optJSONArray("list")?.getJSONObject(0)
                    val from = list?.optString("vod_play_from", "") ?: ""
                    val url = list?.optString("vod_play_url", "") ?: ""
                    val firstFlag = from.split("\$\$\$").firstOrNull() ?: ""
                    val firstEp = url.split("\$\$\$").firstOrNull() ?: ""
                    val episode = firstEp.split("#").firstOrNull() ?: ""
                    val parts = episode.split("\$")
                    if (parts.size >= 2 && firstFlag.isNotBlank()) {
                        step("play", "playerContent", listOf(firstFlag, parts[1], emptyList<String>()))
                    } else {
                        steps["play"] = "SKIPPED (no playable episode parsed)"
                    }
                }.onFailure { steps["play"] = "PARSE_ERROR: ${it.message}" }
            }
        } else {
            steps["detail"] = "SKIPPED (search returned no vod_id)"
            steps["play"] = "SKIPPED"
        }

        return mapOf(
            "className" to session.className,
            "methodCount" to session.methods.size,
            "steps" to steps,
        )
    }

    fun dispose() {
        sessions.clear()
        pool.shutdownNow()
    }
}
