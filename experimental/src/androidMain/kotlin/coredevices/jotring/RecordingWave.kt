package coredevices.jotring

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.os.SystemClock
import android.view.View
import kotlin.math.sin

/** Animated recording status. The ring supplies button state, not a live audio level. */
internal class RecordingWave(context: Context, color: Int) : View(context) {
    private val pen = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        this.color = color
        strokeCap = Paint.Cap.ROUND
    }

    override fun onDraw(canvas: Canvas) {
        val animate = ValueAnimator.areAnimatorsEnabled()
        val phase = if (animate) SystemClock.uptimeMillis() % 900L / 900.0 * 2 * Math.PI else 0.0
        pen.strokeWidth = width / 10f
        repeat(4) { index ->
            val x = width * (index + 0.5f) / 4
            val extent = height * (0.23 + 0.13 * sin(phase + index * 1.7)).toFloat()
            canvas.drawLine(x, height / 2f - extent, x, height / 2f + extent, pen)
        }
        if (animate && isShown) postInvalidateOnAnimation()
    }
}
