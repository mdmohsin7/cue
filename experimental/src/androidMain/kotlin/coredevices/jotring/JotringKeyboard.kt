package coredevices.jotring

import androidx.compose.ui.graphics.toArgb
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.InsetDrawable
import android.graphics.drawable.StateListDrawable
import android.os.SystemClock
import android.view.MotionEvent
import android.view.HapticFeedbackConstants
import coredevices.ring.R
import android.content.res.Configuration
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import android.inputmethodservice.InputMethodService
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.view.Gravity
import android.view.View
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.*
import java.lang.ref.WeakReference
import java.util.UUID
import kotlinx.coroutines.*

class JotringKeyboard : InputMethodService() {
    internal data class Focus(val token: String, val since: Long, val activity: Long, val until: Long = Long.MAX_VALUE)
    companion object {
        @Volatile private var current: Focus? = null
        private var instance = WeakReference<JotringKeyboard>(null)
        private val history = ArrayDeque<Focus>()
        @Synchronized private fun focus(next: Focus?) {
            val now = System.currentTimeMillis()
            current?.let { history.addLast(it.copy(until = now)) }
            while (history.firstOrNull()?.let { now - it.until > 120000 } == true) history.removeFirst()
            current = next
        }
        @Synchronized internal fun atPress(time: Long): Focus? {
            if (System.currentTimeMillis() - time !in 0L..120000L) return null
            return current?.takeIf { time >= it.since } ?: history.lastOrNull { time in it.since until it.until }
        }
        internal fun offer(entry: Entry, token: String) {
            Handler(Looper.getMainLooper()).post {
                val service = instance.get() ?: return@post
                if (!service.isInputViewShown || service.secure() || service.book().contains("inserted." + entry.id)) return@post
                if (current?.token == token && service.currentInputConnection?.commitText(entry.text, 1) == true) {
                    service.book().edit().putBoolean("inserted." + entry.id, true).apply()
                } else {
                    service.pending = entry
                    service.showStatus()
                }
            }
        }
    }
    private val uiScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var activityJob: Job? = null
    private var status: TextView? = null
    private var wave: RecordingWave? = null
    private var capture = "idle"
    private var pending: Entry? = null

    private fun showStatus() {
        wave?.visibility = if (capture == "recording") View.VISIBLE else View.GONE
        status?.apply {
            val offer = pending != null && !secure()
            text = when {
                capture == "recording" -> CaptureState.recordingLabel.value
                capture == "receiving" -> "Receiving recording…"
                capture == "transcribing" -> "Transcribing…"
                offer -> "Insert dictation"
                else -> "Ring dictation"
            }
            isClickable = offer && capture == "idle"
            alpha = if (capture == "idle" && !offer) 0.65f else 1f
        }
    }
    private lateinit var board: LinearLayout
    private var upper = false
    private enum class Page { Letters, Numbers, Symbols, Phrases }
    private var page = Page.Letters
    private var capsLocked = false
    private var lastShift = 0L
    private var shiftKey: View? = null
    private val letters = mutableListOf<Pair<Char, TextView>>()
    private val repeatHandler = Handler(Looper.getMainLooper())
    private val repeatDelete = object : Runnable {
        override fun run() {
            erase()
            repeatHandler.postDelayed(this, 55)
        }
    }
    private val dark: Boolean get() = resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK == android.content.res.Configuration.UI_MODE_NIGHT_YES
    private lateinit var palette: androidx.compose.material3.ColorScheme
    private val paper get() = palette.surfaceContainer.toArgb()
    private val ink get() = palette.onSurface.toArgb()
    private val keyColor get() = palette.surfaceBright.toArgb()
    private fun dp(value: Int) = (value * resources.displayMetrics.density).toInt()
    private val compact get() = resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE
    private val keyRowHeight get() = dp(if (compact) 40 else 58)
    private fun secure(): Boolean {
        val type = currentInputEditorInfo?.inputType ?: return true
        return (type and InputType.TYPE_MASK_CLASS == InputType.TYPE_CLASS_TEXT && type and InputType.TYPE_MASK_VARIATION in
            setOf(InputType.TYPE_TEXT_VARIATION_PASSWORD, InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD, InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD)) ||
            (type and InputType.TYPE_MASK_CLASS == InputType.TYPE_CLASS_NUMBER && type and InputType.TYPE_MASK_VARIATION == InputType.TYPE_NUMBER_VARIATION_PASSWORD)
    }
    override fun onCreateInputView(): View {
        palette = journalPalette(this, dark)
        board = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutDirection = View.LAYOUT_DIRECTION_LTR
            setBackgroundColor(paper)
            setPadding(dp(3), dp(4), dp(3), dp(6))
            ViewCompat.setOnApplyWindowInsetsListener(this) { view, insets ->
                val bars = (ViewCompat.getRootWindowInsets(view) ?: insets)
                    .getInsets(WindowInsetsCompat.Type.navigationBars())
                val bottomGap = if (bars.bottom > 0 && !compact) dp(28) else dp(6)
                view.setPadding(dp(3) + bars.left, dp(4), dp(3) + bars.right, bottomGap + bars.bottom)
                insets
            }
        }
        drawKeys()
        return board
    }
    override fun onWindowShown() {
        super.onWindowShown()
        if (::board.isInitialized) ViewCompat.requestApplyInsets(board)
    }
    override fun onStartInputView(info: EditorInfo?, restarting: Boolean) {
        super.onStartInputView(info, restarting)
        instance = WeakReference(this)
        activityJob?.cancel()
        activityJob = uiScope.launch { kotlinx.coroutines.flow.combine(CaptureState.activity, CaptureState.recordingLabel) { state, _ -> state }.collect { capture = it; showStatus() } }
        newFocus()
        capsLocked = false
        lastShift = 0L
        upper = autoCapitalize()
        page = when (info?.inputType?.and(InputType.TYPE_MASK_CLASS)) {
            InputType.TYPE_CLASS_NUMBER, InputType.TYPE_CLASS_PHONE, InputType.TYPE_CLASS_DATETIME -> Page.Numbers
            else -> Page.Letters
        }
        if (::board.isInitialized) drawKeys()
    }
    override fun onFinishInputView(finishingInput: Boolean) {
        repeatHandler.removeCallbacks(repeatDelete)
        activityJob?.cancel()
        pending = null
        focus(null)
        super.onFinishInputView(finishingInput)
    }
    override fun onUpdateSelection(oldSelStart: Int, oldSelEnd: Int, newSelStart: Int, newSelEnd: Int, candidatesStart: Int, candidatesEnd: Int) {
        super.onUpdateSelection(oldSelStart, oldSelEnd, newSelStart, newSelEnd, candidatesStart, candidatesEnd)
        if (oldSelStart != newSelStart || oldSelEnd != newSelEnd) {
            if (current != null) newFocus()
            if (page == Page.Letters && !capsLocked && lastShift == 0L) setCase(autoCapitalize())
        }
    }
    private fun newFocus() {
        val now = System.currentTimeMillis()
        focus(if (secure()) null else Focus(UUID.randomUUID().toString(), now, now))
    }
    private fun row(height: Int = keyRowHeight): LinearLayout =
        LinearLayout(this).also { board.addView(it, -1, height) }

    private fun autoCapitalize(): Boolean {
        val type = currentInputEditorInfo?.inputType ?: return false
        if (type and InputType.TYPE_MASK_CLASS != InputType.TYPE_CLASS_TEXT) return false
        val flags = type and (InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS or InputType.TYPE_TEXT_FLAG_CAP_WORDS or InputType.TYPE_TEXT_FLAG_CAP_SENTENCES)
        return flags != 0 && (currentInputConnection?.getCursorCapsMode(flags) ?: 0) != 0
    }

    private fun setCase(enabled: Boolean) {
        if (upper != enabled) {
            upper = enabled
            letters.forEach { (ch, face) ->
                val label = if (upper) ch.uppercase() else ch.toString()
                face.text = label
                (face.parent as View).contentDescription = label
            }
        }
        shiftKey?.apply {
            isSelected = enabled
            contentDescription = if (capsLocked) "Caps lock" else "Shift"
        }
    }

    private fun insert(text: String) {
        currentInputConnection?.commitText(text, 1)
        lastShift = 0L
        if (!capsLocked && upper) setCase(false)
    }

    private fun erase() {
        val editor = currentInputConnection ?: return
        if (!editor.getSelectedText(0).isNullOrEmpty()) editor.commitText("", 1)
        else editor.deleteSurroundingTextInCodePoints(1, 0)
    }

    private fun switchPage(next: Page) {
        page = next
        drawKeys()
    }

    private fun cap(row: LinearLayout, label: String, weight: Float = 1f, icon: Int = 0,
                    command: Boolean = false, primary: Boolean = false, hint: String? = null,
                    letter: Char? = null, blank: Boolean = false, longPress: (() -> Unit)? = null,
                    click: () -> Unit): View {
        val tint = if (primary) palette.onPrimaryContainer.toArgb() else ink
        val fill = when {
            primary -> palette.primaryContainer.toArgb()
            command -> palette.surfaceContainerHighest.toArgb()
            else -> keyColor
        }
        fun shape(color: Int) = GradientDrawable().apply {
            setColor(color)
            cornerRadius = dp(if (primary) 24 else 7).toFloat()
        }
        val states = StateListDrawable().apply {
            addState(intArrayOf(android.R.attr.state_pressed), shape(palette.secondaryContainer.toArgb()))
            addState(intArrayOf(android.R.attr.state_selected), shape(palette.secondaryContainer.toArgb()))
            addState(intArrayOf(), shape(fill))
        }
        val cell = FrameLayout(this).apply {
            contentDescription = label
            isFocusable = true
            background = InsetDrawable(states, dp(2), dp(4), dp(2), dp(4))
        }
        if (icon != 0) {
            cell.addView(ImageView(this).apply {
                setImageResource(icon)
                setColorFilter(tint)
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            }, FrameLayout.LayoutParams(dp(24), dp(24), Gravity.CENTER))
        } else if (!blank) {
            val face = TextView(this).apply {
                text = label
                textSize = if (label.length > 1) 15f else 24f
                setTextColor(tint)
                gravity = Gravity.CENTER
                includeFontPadding = false
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            }
            cell.addView(face)
            if (letter != null) letters.add(letter to face)
        }
        if (hint != null) cell.addView(TextView(this).apply {
            text = hint
            textSize = 10f
            gravity = Gravity.END
            includeFontPadding = false
            setTextColor(tint)
            alpha = 0.7f
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
        }, FrameLayout.LayoutParams(-2, -2, Gravity.TOP or Gravity.END).apply {
            topMargin = dp(2); marginEnd = dp(3)
        })
        cell.setOnClickListener { click() }
        if (longPress != null) cell.setOnLongClickListener { longPress(); true }
        cell.setOnTouchListener { view, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> view.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> if (icon == R.drawable.jotring_key_delete) repeatHandler.removeCallbacks(repeatDelete)
                MotionEvent.ACTION_MOVE -> if (icon == R.drawable.jotring_key_delete &&
                    (event.x !in 0f..view.width.toFloat() || event.y !in 0f..view.height.toFloat())) repeatHandler.removeCallbacks(repeatDelete)
            }
            false
        }
        row.addView(cell, LinearLayout.LayoutParams(0, -1, weight))
        return cell
    }

    private fun drawKeys() {
        repeatHandler.removeCallbacks(repeatDelete)
        palette = journalPalette(this, dark)
        board.setBackgroundColor(paper)
        board.removeAllViews()
        status = TextView(this).apply {
            setTextColor(ink)
            gravity = Gravity.CENTER
            textSize = 13f
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            setOnClickListener {
                val entry = pending ?: return@setOnClickListener
                if (!secure() && !book().contains("inserted." + entry.id) && currentInputConnection?.commitText(entry.text, 1) == true) {
                    book().edit().putBoolean("inserted." + entry.id, true).apply()
                    pending = null
                    showStatus()
                }
            }
        }
        val strip = row(dp(if (compact) 32 else 44))
        strip.gravity = Gravity.CENTER
        wave = RecordingWave(this, ink)
        strip.addView(wave, LinearLayout.LayoutParams(dp(22), dp(20)).apply { marginEnd = dp(6) })
        strip.addView(status, -2, -1)
        showStatus()
        letters.clear()
        shiftKey = null
        if (page == Page.Phrases) {
            val headerHeight = dp(48)
            val contentHeight = keyRowHeight * 4 - headerHeight
            val top = row(headerHeight)
            top.addView(ImageButton(this).apply {
                contentDescription = "Back to keyboard"
                setImageResource(R.drawable.jotring_keyboard_back)
                scaleType = ImageView.ScaleType.CENTER
                setColorFilter(ink)
                setPadding(0, 0, 0, 0)
                val ripple = android.util.TypedValue()
                theme.resolveAttribute(android.R.attr.selectableItemBackgroundBorderless, ripple, true)
                setBackgroundResource(ripple.resourceId)
                setOnClickListener { switchPage(Page.Letters) }
            }, dp(48), headerHeight)
            top.addView(TextView(this).apply {
                text = "Saved phrases"; textSize = 16f; gravity = Gravity.CENTER_VERTICAL; setTextColor(ink)
            }, LinearLayout.LayoutParams(0, -1, 1f))
            val scroll = ScrollView(this).apply { isFillViewport = true }
            val list = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
            scroll.addView(list)
            board.addView(scroll, -1, contentHeight)
            val entries = Entry.all(this).filter { it.dictationTarget == null && it.text.isNotBlank() }
            if (entries.isEmpty()) list.addView(TextView(this).apply {
                text = "No saved phrases"; gravity = Gravity.CENTER; setTextColor(ink)
            }, -1, contentHeight)
            entries.forEach { entry -> list.addView(TextView(this).apply {
                text = entry.text; textSize = 16f; maxLines = 2; setTextColor(ink)
                minHeight = dp(48); gravity = Gravity.CENTER_VERTICAL
                setPadding(dp(18), dp(6), dp(18), dp(6))
                setOnClickListener { insert(entry.text); switchPage(Page.Letters) }
            }) }
            return
        }
        val rows = when (page) {
            Page.Letters -> listOf("qwertyuiop", "asdfghjkl", "zxcvbnm")
            Page.Numbers -> listOf("1234567890", "@#$%&-+()", "!\"':;/?")
            else -> listOf("~`|•√π÷×§∆", "£¢€¥^°={}", "_\\[]<>*")
        }
        rows.forEachIndexed { index, chars ->
            val line = row()
            if (index == 1) line.addView(Space(this), LinearLayout.LayoutParams(0, 1, 0.5f))
            if (index == 2) {
                if (page == Page.Letters) {
                    shiftKey = cap(line, "Shift", 1.5f, R.drawable.jotring_key_shift, command = true) {
                        val now = SystemClock.uptimeMillis()
                        val doubleTap = lastShift != 0L && now - lastShift < android.view.ViewConfiguration.getDoubleTapTimeout()
                        capsLocked = !capsLocked && doubleTap
                        lastShift = now
                        setCase(capsLocked || !upper)
                    }
                    setCase(upper)
                } else cap(line, if (page == Page.Numbers) "=/<" else "123", 1.5f, command = true) {
                    switchPage(if (page == Page.Numbers) Page.Symbols else Page.Numbers)
                }
            }
            chars.forEachIndexed { column, ch ->
                val isLetter = page == Page.Letters
                val digit = if (isLetter && index == 0) ((column + 1) % 10).toString() else null
                cap(line, if (isLetter && upper) ch.uppercase() else ch.toString(),
                    letter = ch.takeIf { isLetter }, hint = digit,
                    longPress = digit?.let { { insert(it) } }) {
                    insert(if (isLetter && upper) ch.uppercase() else ch.toString())
                }
            }
            if (index == 1) line.addView(Space(this), LinearLayout.LayoutParams(0, 1, 0.5f))
            if (index == 2) cap(line, "Backspace", 1.5f, R.drawable.jotring_key_delete, command = true,
                longPress = { repeatDelete.run() }, click = ::erase)
        }
        val bottom = row()
        cap(bottom, if (page == Page.Letters) "?123" else "ABC", 1.4f, command = true) {
            switchPage(if (page == Page.Letters) Page.Numbers else Page.Letters)
        }
        val inputType = currentInputEditorInfo?.inputType ?: 0
        val separator = if (inputType and InputType.TYPE_MASK_CLASS == InputType.TYPE_CLASS_TEXT) {
            when (inputType and InputType.TYPE_MASK_VARIATION) {
                InputType.TYPE_TEXT_VARIATION_EMAIL_ADDRESS, InputType.TYPE_TEXT_VARIATION_WEB_EMAIL_ADDRESS -> "@"
                InputType.TYPE_TEXT_VARIATION_URI -> "/"
                else -> ","
            }
        } else ","
        cap(bottom, separator) { insert(separator) }
        if (!secure()) cap(bottom, "Saved phrases", icon = R.drawable.jotring_key_phrases, command = true) { switchPage(Page.Phrases) }
        cap(bottom, "Space", 4f, blank = true, longPress = { getSystemService(InputMethodManager::class.java).showInputMethodPicker() }) { insert(" ") }
        cap(bottom, ".") { insert(".") }
        val info = currentInputEditorInfo
        val action = if (info == null || info.imeOptions and EditorInfo.IME_FLAG_NO_ENTER_ACTION != 0) EditorInfo.IME_ACTION_NONE
            else info.imeOptions and EditorInfo.IME_MASK_ACTION
        val (label, icon) = when (action) {
            EditorInfo.IME_ACTION_SEARCH -> "Search" to R.drawable.jotring_key_search
            EditorInfo.IME_ACTION_DONE -> "Done" to R.drawable.jotring_key_done
            EditorInfo.IME_ACTION_SEND -> "Send" to R.drawable.jotring_key_send
            EditorInfo.IME_ACTION_GO -> "Go" to R.drawable.jotring_key_go
            EditorInfo.IME_ACTION_NEXT -> "Next" to R.drawable.jotring_key_next
            EditorInfo.IME_ACTION_PREVIOUS -> "Previous" to R.drawable.jotring_key_previous
            else -> "Return" to R.drawable.jotring_key_return
        }
        cap(bottom, label, 1.4f, icon, primary = true) {
            if (!sendDefaultEditorAction(true)) insert("\n")
        }
    }
    override fun onDestroy() { uiScope.cancel(); super.onDestroy() }
    override fun onEvaluateFullscreenMode() = false
}
