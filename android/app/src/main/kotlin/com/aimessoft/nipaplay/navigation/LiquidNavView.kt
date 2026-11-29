package com.aimessoft.nipaplay.navigation

import android.content.Context
import android.content.ContextWrapper
import android.os.Build
import android.view.View
import android.view.Gravity
import android.view.ViewTreeObserver
import android.widget.FrameLayout
import androidx.annotation.RequiresApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.text.BasicText
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material.icons.outlined.*
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.fragment.app.FragmentActivity
import androidx.lifecycle.setViewTreeLifecycleOwner
import androidx.savedstate.setViewTreeSavedStateRegistryOwner
import com.aimessoft.nipaplay.glass.component.FloatingBottomBar
import com.aimessoft.nipaplay.glass.component.FloatingBottomBarItem
import com.aimessoft.nipaplay.glass.theme.LocalLiquidDark
import io.flutter.embedding.android.FlutterView
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import top.yukonga.miuix.kmp.theme.LocalContentColor
import top.yukonga.miuix.kmp.theme.MiuixTheme

class LiquidNavFactory(private val messenger: BinaryMessenger) :
    PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val configuration = args as? Map<*, *> ?: emptyMap<Any, Any>()
        if (Build.VERSION.SDK_INT >= 33) return ComposeLiquidNavView(context, messenger, viewId, configuration)
        val legacy = LegacyLiquidNavView(context, messenger, viewId, configuration)
        val density = context.resources.displayMetrics.density
        val container = FrameLayout(context).apply {
            addView(legacy.getView(), FrameLayout.LayoutParams(-1, (64 * density).toInt(), Gravity.CENTER).apply {
                leftMargin = (16 * density).toInt()
                rightMargin = leftMargin
            })
        }
        return object : PlatformView {
            override fun getView(): View = container
            override fun dispose() = legacy.dispose()
        }
    }
}

private data class NavItem(val label: String, val symbol: String)

private val defaultNavItems = listOf(
    NavItem("首页", "house.fill"),
    NavItem("媒体库", "rectangle.stack.fill"),
    NavItem("账号", "person.crop.circle.fill"),
)

private data class NavConfiguration(
    val selectedIndex: Int = 0,
    val primary: Int = android.graphics.Color.BLUE,
    val onSurface: Int = android.graphics.Color.BLACK,
    val surface: Int = android.graphics.Color.WHITE,
    val dark: Boolean = false,
    val rtl: Boolean = false,
    val textScale: Float = 1f,
    val progressiveBlur: Boolean = false,
    val items: List<NavItem> = defaultNavItems,
) {
    fun update(values: Map<*, *>): NavConfiguration {
        val incomingItems = (values["items"] as? List<*>)?.mapNotNull { raw ->
            val item = raw as? Map<*, *> ?: return@mapNotNull null
            val label = (item["label"] as? String)?.takeIf { it.isNotBlank() }
                ?: return@mapNotNull null
            NavItem(label, item["symbol"] as? String ?: "")
        }?.takeIf { it.isNotEmpty() } ?: items
        return copy(
            selectedIndex = (values["selectedIndex"] as? Number)?.toInt()
                ?.coerceIn(0, incomingItems.size - 1)
                ?: selectedIndex.coerceIn(0, incomingItems.size - 1),
            primary = (values["primary"] as? Number)?.toInt() ?: primary,
            onSurface = (values["onSurface"] as? Number)?.toInt() ?: onSurface,
            surface = (values["surface"] as? Number)?.toInt() ?: surface,
            dark = values["dark"] as? Boolean ?: dark,
            rtl = values["rtl"] as? Boolean ?: rtl,
            textScale = (values["textScale"] as? Number)?.toFloat()?.coerceIn(1f, 1.3f) ?: textScale,
            progressiveBlur = values["progressiveBlur"] as? Boolean ?: progressiveBlur,
            items = incomingItems,
        )
    }
}

private fun navIcon(symbol: String, selected: Boolean): ImageVector {
    val name = symbol.removeSuffix(".fill")
    return when (name) {
        "house" -> if (selected) Icons.Filled.Home else Icons.Outlined.Home
        "play.rectangle" -> if (selected) Icons.Filled.PlayCircle else Icons.Outlined.PlayCircle
        "cloud" -> if (selected) Icons.Filled.Cloud else Icons.Outlined.Cloud
        "rectangle.stack" -> if (selected) Icons.Filled.VideoLibrary else Icons.Outlined.VideoLibrary
        "arrow.down.circle" -> if (selected) Icons.Filled.Download else Icons.Outlined.Download
        "person.crop.circle" -> if (selected) Icons.Filled.Person else Icons.Outlined.Person
        "captions.bubble" -> if (selected) Icons.Filled.Subtitles else Icons.Outlined.Subtitles
        else -> if (selected) Icons.Filled.Circle else Icons.Outlined.Circle
    }
}

@RequiresApi(33)
private class ComposeLiquidNavView(
    context: Context, messenger: BinaryMessenger, id: Int, configuration: Map<*, *>
) : FrameLayout(context), PlatformView {
    private val channel = MethodChannel(messenger, "com.aimessoft.nipaplay/liquid_nav/$id")
    private var config by mutableStateOf(NavConfiguration().update(configuration))
    private val backdrop = FlutterBackdrop()
    private val compose = ComposeView(context)
    private var flutter: FlutterView? = null
    private var observer: ViewTreeObserver? = null
    private var disposed = false
    private val preDraw = ViewTreeObserver.OnPreDrawListener {
        val source = flutter?.currentImageSurface
        if (source !== backdrop.source || source?.isDirty == true) {
            backdrop.source = source
            backdrop.frame.intValue++
        }
        true
    }

    init {
        clipChildren = false
        clipToPadding = false
        var activityContext: Context = context
        while (activityContext is ContextWrapper && activityContext !is FragmentActivity) {
            activityContext = activityContext.baseContext
        }
        val activity = activityContext as FragmentActivity
        compose.setViewTreeLifecycleOwner(activity)
        compose.setViewTreeSavedStateRegistryOwner(activity)
        addView(compose, LayoutParams(-1, -1))
        compose.setContent {
            val config = config
            val density = LocalDensity.current
            CompositionLocalProvider(
                LocalLiquidDark provides config.dark,
                LocalLayoutDirection provides if (config.rtl) LayoutDirection.Rtl else LayoutDirection.Ltr,
                LocalDensity provides Density(density.density, config.textScale),
            ) {
                MiuixTheme {
                    Box(Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                        val items = config.items
                        val tabsCount = items.size.coerceAtLeast(1)
                        FloatingBottomBar(
                            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp),
                            selectedIndex = config.selectedIndex.coerceIn(0, tabsCount - 1),
                            onSelected = { index ->
                                if (!disposed && index in items.indices) {
                                    this@ComposeLiquidNavView.config = this@ComposeLiquidNavView.config.copy(selectedIndex = index)
                                    channel.invokeMethod("select", index)
                                }
                            },
                            backdrop = backdrop,
                            tabsCount = tabsCount,
                            isBlurEnabled = true,
                            progressiveBlur = config.progressiveBlur,
                            accentColor = Color(config.primary),
                            tabContentColor = Color(config.onSurface),
                            surfaceContainer = Color(config.surface),
                        ) { activateTab ->
                            items.forEachIndexed { index, item ->
                                val selected = config.selectedIndex == index
                                FloatingBottomBarItem(
                                    selected = selected,
                                    onClick = { activateTab(index) },
                                    modifier = Modifier.defaultMinSize(minWidth = 56.dp),
                                ) {
                                    Image(
                                        imageVector = navIcon(item.symbol, selected),
                                        contentDescription = item.label,
                                        modifier = Modifier.size(24.dp),
                                        colorFilter = ColorFilter.tint(LocalContentColor.current),
                                    )
                                    BasicText(
                                        text = item.label,
                                        style = TextStyle(color = LocalContentColor.current, fontSize = 11.sp, lineHeight = 14.sp),
                                        maxLines = 1,
                                        softWrap = false,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        channel.setMethodCallHandler { call, result ->
            if (call.method == "configure" && !disposed) {
                config = config.update(call.arguments as? Map<*, *> ?: emptyMap<Any, Any>())
                result.success(null)
            } else result.notImplemented()
        }
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        var ancestor = parent
        while (ancestor != null && ancestor !is FlutterView) ancestor = ancestor.parent
        flutter = ancestor as? FlutterView
        observer = viewTreeObserver
        observer?.addOnPreDrawListener(preDraw)
    }

    override fun onDetachedFromWindow() {
        detachBackdrop()
        super.onDetachedFromWindow()
    }

    private fun detachBackdrop() {
        if (observer?.isAlive == true) observer?.removeOnPreDrawListener(preDraw)
        observer = null
        flutter = null
        backdrop.source = null
    }

    override fun getView(): View = this

    override fun dispose() {
        disposed = true
        channel.setMethodCallHandler(null)
        detachBackdrop()
        compose.disposeComposition()
    }
}
