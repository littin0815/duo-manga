package io.github.kyosee.venera

import android.app.Activity
import android.app.Presentation
import android.content.Context
import android.graphics.Color
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.view.Display
import android.view.WindowManager
import io.flutter.FlutterInjector
import io.flutter.embedding.android.FlutterView
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * 雙屏掌機（例如 Retroid Pocket Duo）的第二個螢幕。
 *
 * 主程式留在啟動它的螢幕。閱讀時，在另一個螢幕開一個 [Presentation]，裡面放一個
 * 獨立的 Flutter 引擎（Dart 入口 `dualScreenMain`），只負責顯示主程式傳來的圖。
 *
 * 主引擎的通道 `venera/dual_screen`：
 *  - info  → {available, mainIsTop}
 *  - open  → 顯示另一個螢幕的畫面
 *  - show  → 原樣轉給第二個引擎（圖片位元組或文字）
 *  - close → 收起畫面（引擎留著，下次開閱讀頁比較快）
 */
class DualScreen(private val activity: Activity, messenger: BinaryMessenger) {
    private val tag = "DualScreen"
    private val displayManager = activity.getSystemService(DisplayManager::class.java)

    private var engine: FlutterEngine? = null
    private var secondaryChannel: MethodChannel? = null
    private var secondaryReady = false
    private var presentation: SecondaryPresentation? = null

    /**
     * 第二個引擎還沒準備好時，要顯示的內容先排隊，準備好再依序送出
     * （書架會連續送清單和很多張封面，不能只留最後一則）。
     */
    private val pendingShow = ArrayList<Any?>()
    private var wantOpen = false

    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(displayId: Int) {
            if (wantOpen && presentation == null) showPresentation()
        }

        override fun onDisplayRemoved(displayId: Int) {
            if (presentation?.display?.displayId == displayId) dismissPresentation()
        }

        // 主畫面轉向（例如閱讀頁鎖定直向）時，另一個螢幕的內容也跟著轉
        override fun onDisplayChanged(displayId: Int) {
            sendRotation()
            sendGeometry()
        }
    }

    private var sentTurns = -1

    /** 閱讀頁在 App 內的旋轉（順時針 90° 的次數），由 Dart 端設定。 */
    private var userTurns = 0

    private fun base(d: Display) = if (d.mode.physicalHeight > d.mode.physicalWidth) 1 else 0

    /** 主畫面相對「平常拿法」被系統轉了幾個 90°（順時針）。 */
    private fun displayTurns(): Int {
        val main = currentDisplay() ?: return 0
        return (((main.rotation - base(main)) % 4) + 4) % 4
    }

    /** 螢幕目前方向下的實際像素大小（不受 App 所在螢幕影響）。 */
    private fun sizeOf(d: Display): Pair<Int, Int> {
        val w = d.mode.physicalWidth
        val h = d.mode.physicalHeight
        val rotated = d.rotation == android.view.Surface.ROTATION_90 ||
            d.rotation == android.view.Surface.ROTATION_270
        return if (rotated) h to w else w to h
    }

    /** 螢幕被系統（自動旋轉）轉離平常拿法幾個 90°。 */
    private fun ownTurns(d: Display) = (((d.rotation - base(d)) % 4) + 4) % 4

    private fun geometry(): Map<String, Any> {
        val other = presentation?.display ?: otherDisplay()
        // 另一個螢幕被自動旋轉轉過去時，內容會轉回來（見 quarterTurns），
        // 所以回報它平常拿法下的大小
        val (ow, oh) = other?.let {
            val (w, h) = sizeOf(it)
            if (ownTurns(it) % 2 == 1) h to w else w to h
        } ?: (0 to 0)
        return mapOf("displayTurns" to displayTurns(), "otherWidth" to ow, "otherHeight" to oh)
    }

    private var sentGeometry: Map<String, Any>? = null

    private fun sendGeometry() {
        val g = geometry()
        if (g == sentGeometry) return
        sentGeometry = g
        mainChannel.invokeMethod("geometry", g)
    }

    private var lastStick = 0f to 0f

    /** 類比搖桿（-1..1），變化夠大才送，避免每一幀都塞訊息。 */
    fun onStick(x: Float, y: Float) {
        val (lx, ly) = lastStick
        val atRest = x == 0f && y == 0f
        if (!atRest && Math.abs(x - lx) < 0.02f && Math.abs(y - ly) < 0.02f) return
        if (atRest && lx == 0f && ly == 0f) return
        lastStick = x to y
        mainChannel.invokeMethod("stick", mapOf("x" to x.toDouble(), "y" to y.toDouble()))
    }

    /**
     * 另一個螢幕的內容要順時針轉幾個 90 度，才會和主畫面朝同一個方向。
     *
     * 平常拿法下兩個螢幕都是橫向畫面。每個螢幕「平常拿法」的旋轉值：天生直立的面板
     * （RP Duo 上螢幕，1080×1920）是 1，天生橫向的面板是 0。主畫面相對平常拿法轉了
     * 多少，另一個螢幕的內容就轉多少（再扣掉另一個螢幕自己被系統轉掉的部分）。
     */
    private fun quarterTurns(): Int {
        val main = currentDisplay() ?: return 0
        val other = presentation?.display ?: otherDisplay() ?: return 0
        // 另一個螢幕自己被自動旋轉轉了多少，內容就轉回來多少（扣掉；實機確認過，
        // 用加的會上下左右顛倒）
        val turns = (main.rotation - base(main)) - (other.rotation - base(other)) + userTurns
        return ((turns % 4) + 4) % 4
    }

    private fun sendRotation(force: Boolean = false) {
        if (!secondaryReady) return
        val turns = quarterTurns()
        if (!force && turns == sentTurns) return
        sentTurns = turns
        Log.i(tag, "rotate turns=$turns")
        secondaryChannel?.invokeMethod("rotate", turns)
    }

    private val mainChannel = MethodChannel(messenger, "venera/dual_screen")

    init {
        mainChannel.setMethodCallHandler { call, res ->
            when (call.method) {
                "info" -> {
                    val other = otherDisplay()
                    val main = currentDisplay()
                    Log.i(tag, "info main=${main?.displayId} other=${other?.displayId}")
                    res.success(
                        mapOf(
                            "available" to (other != null),
                            "mainIsTop" to (other != null && main != null && area(main) >= area(other)),
                        ) + geometry()
                    )
                }
                // 跨屏放大時只更新位置，不動 pendingShow（重開畫面時仍要用完整的圖）
                "span", "zoom" -> {
                    if (secondaryReady) secondaryChannel?.invokeMethod(call.method, call.arguments)
                    res.success(null)
                }
                "userTurns" -> {
                    userTurns = (call.arguments as? Int) ?: 0
                    sendRotation(force = true)
                    res.success(null)
                }
                "open" -> {
                    wantOpen = true
                    showPresentation()
                    res.success(presentation != null)
                }
                "show" -> {
                    // 留一行紀錄方便用 adb logcat -s DualScreen 追問題（不印出圖片內容）
                    (call.arguments as? Map<*, *>)?.let { a ->
                        Log.i(tag, "show keys=${a.keys} ready=$secondaryReady presentation=${presentation != null}")
                    }
                    if (secondaryReady) {
                        secondaryChannel?.invokeMethod("show", call.arguments)
                    } else {
                        pendingShow.add(call.arguments)
                        if (pendingShow.size > 300) pendingShow.removeAt(0)
                    }
                    res.success(null)
                }
                "close" -> {
                    wantOpen = false
                    pendingShow.clear()
                    dismissPresentation()
                    res.success(null)
                }
                else -> res.notImplemented()
            }
        }
        displayManager.registerDisplayListener(displayListener, null)
    }

    fun dispose() {
        displayManager.unregisterDisplayListener(displayListener)
        dismissPresentation()
        engine?.destroy()
        engine = null
        secondaryChannel = null
        secondaryReady = false
    }

    /** App 回到前景時，若閱讀頁還開著就把畫面補回來（例如另一個螢幕被系統收掉）。 */
    fun onResume() {
        if (wantOpen && presentation == null) showPresentation()
    }

    /** App 離開前景時收起另一個螢幕的畫面，不要擋住使用者正在用的其他 App。 */
    fun onStop() {
        dismissPresentation()
    }

    @Suppress("DEPRECATION")
    private fun currentDisplay(): Display? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) activity.display
        else activity.windowManager.defaultDisplay

    /** 除了主程式所在的螢幕以外，第一個可用的公開螢幕。 */
    private fun otherDisplay(): Display? {
        val mainId = currentDisplay()?.displayId ?: Display.DEFAULT_DISPLAY
        fun ok(d: Display) = d.displayId != mainId &&
            (d.flags and Display.FLAG_PRIVATE) == 0 && d.isValid
        return displayManager.getDisplays(DisplayManager.DISPLAY_CATEGORY_PRESENTATION).firstOrNull(::ok)
            ?: displayManager.displays.firstOrNull(::ok)
    }

    private fun area(d: Display): Long = d.mode.physicalWidth.toLong() * d.mode.physicalHeight

    private fun ensureEngine(): FlutterEngine {
        engine?.let { return it }
        // 不自動註冊外掛：第二個引擎只顯示圖片，不需要也不該初始化其他外掛。
        val e = FlutterEngine(activity.applicationContext, null, false)
        val channel = MethodChannel(e.dartExecutor.binaryMessenger, "venera/dual_screen_secondary")
        channel.setMethodCallHandler { call, res ->
            when (call.method) {
                "ready" -> {
                    secondaryReady = true
                    sendRotation(force = true)
                    for (msg in pendingShow) channel.invokeMethod("show", msg)
                    pendingShow.clear()
                }
                // 另一個螢幕的點擊、滑動，轉給主程式翻頁
                "gesture" -> mainChannel.invokeMethod("gesture", call.arguments)
            }
            res.success(null)
        }
        secondaryChannel = channel
        val loader = FlutterInjector.instance().flutterLoader()
        e.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "dualScreenMain")
        )
        engine = e
        return e
    }

    private fun showPresentation() {
        if (presentation != null || activity.isFinishing) return
        val display = otherDisplay() ?: return
        try {
            val p = SecondaryPresentation(activity, display, ensureEngine())
            p.setOnDismissListener { if (presentation === p) presentation = null }
            p.show()
            presentation = p
            sendRotation()
        } catch (e: Exception) {
            // 例如另一個螢幕剛好被拔掉，或系統不允許在那個螢幕開視窗。
            Log.w(tag, "Failed to show presentation", e)
            presentation = null
        }
    }

    private fun dismissPresentation() {
        val p = presentation ?: return
        presentation = null
        try {
            p.dismiss()
        } catch (e: Exception) {
            Log.w(tag, "Failed to dismiss presentation", e)
        }
    }
}

/** 另一個螢幕上的視窗：全螢幕放一個接到第二個引擎的 FlutterView。 */
private class SecondaryPresentation(
    outer: Context,
    display: Display,
    private val engine: FlutterEngine,
) : Presentation(outer, display) {
    private var view: FlutterView? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window?.apply {
            setBackgroundDrawable(android.graphics.drawable.ColorDrawable(Color.BLACK))
            addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            addFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN)
            // 不搶焦點：手把、按鍵永遠送到主畫面；觸控照樣收得到
            addFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE)
            // 只有 NOT_FOCUSABLE 的視窗會被排在鍵盤上面，把下螢幕的鍵盤蓋住；
            // 加上 ALT_FOCUSABLE_IM 讓鍵盤疊在書架上面，主畫面才打得了字
            addFlags(WindowManager.LayoutParams.FLAG_ALT_FOCUSABLE_IM)
        }
        val v = FlutterView(context)
        setContentView(v)
        v.attachToFlutterEngine(engine)
        view = v
    }

    override fun onStart() {
        super.onStart()
        engine.lifecycleChannel.appIsResumed()
    }

    override fun onStop() {
        view?.detachFromFlutterEngine()
        view = null
        engine.lifecycleChannel.appIsPaused()
        super.onStop()
    }
}
