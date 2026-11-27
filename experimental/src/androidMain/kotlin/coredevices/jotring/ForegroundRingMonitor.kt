package coredevices.jotring

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.le.*
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.SystemClock
import android.util.Log
import com.wtlp.haversinesatellitelibrary.HaversineAdvertisement
import com.wtlp.haversinesatellitelibrary.HaversinePermissionsDelegate
import coredevices.haversine.KMPHaversineSatelliteManager
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner

/**
 * A connected Index can spend several seconds transferring audio without broadcasting
 * button edges. For the ring being observed in the foreground, let the first released
 * advertisement start normal sync. The SDK still publishes held advertisements to its
 * listeners before deciding whether to connect.
 */
internal object ForegroundRingSync {
    @Volatile var address: String? = null

    fun install(manager: KMPHaversineSatelliteManager) {
        val environment = manager.environment
        val original = environment.permissionsDelegate
        environment.permissionsDelegate = object : HaversinePermissionsDelegate by original {
            override fun shouldHandleAdvertisement(advertisement: HaversineAdvertisement?): Boolean {
                advertisement?.data?.let { data ->
                    CaptureState.packet(advertisement.id.rawValue, data.inCollectionState,
                        data.collectionCount and 255, advertisement.date.time, direct = false)
                }
                if (!original.shouldHandleAdvertisement(advertisement)) return false
                val observed = address ?: return true
                if (advertisement?.data?.inCollectionState != true) return true
                return !advertisement.id.rawValue.replace(":", "").equals(observed, ignoreCase = true)
            }
        }
    }
}

/** The SDK keeps its background sync scan. While Notebook is visible, request unbatched button updates. */
@SuppressLint("MissingPermission")
@Composable internal fun ForegroundRingMonitor(ctx: Context, ringId: String?) {
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    DisposableEffect(ctx, ringId, lifecycle) {
        val address = ringId?.replace(":", "")?.uppercase()?.chunked(2)?.joinToString(":")
        var active: BluetoothLeScanner? = null
        val callback = object : ScanCallback() {
            override fun onScanFailed(errorCode: Int) {
                active = null
                ForegroundRingSync.address = null
                Log.w("JotringCapture", "Foreground scan unavailable ($errorCode)")
            }

            override fun onScanResult(callbackType: Int, result: ScanResult) {
                if (active == null || address == null) return
                val fields = result.scanRecord?.manufacturerSpecificData ?: return
                if (fields.size() != 1) return
                val data = fields.valueAt(0)
                // Index manufacturer payload, excluding the Bluetooth company ID.
                if (data.size < 6) return
                val age = (SystemClock.elapsedRealtimeNanos() - result.timestampNanos) / 1_000_000
                if (age !in 0L..1500L) return
                CaptureState.packet(address, (data[5].toInt() and 0x20) != 0,
                    data[4].toInt() and 255, System.currentTimeMillis() - age, direct = true)
            }
        }
        fun start() {
            if (active != null || address == null || !BluetoothAdapter.checkBluetoothAddress(address)) return
            if (Build.VERSION.SDK_INT >= 31 && ctx.checkSelfPermission(Manifest.permission.BLUETOOTH_SCAN) != PackageManager.PERMISSION_GRANTED) return
            runCatching {
                val scanner = ctx.getSystemService(BluetoothManager::class.java).adapter?.bluetoothLeScanner ?: return
                val filter = ScanFilter.Builder().setDeviceAddress(address).build()
                val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).setReportDelay(0).build()
                scanner.startScan(listOf(filter), settings, callback)
                active = scanner
                ForegroundRingSync.address = address.replace(":", "")
            }
        }
        fun stop() {
            val scanner = active
            ForegroundRingSync.address = null
            active = null
            runCatching { scanner?.stopScan(callback) }
        }
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_RESUME -> start()
                Lifecycle.Event.ON_PAUSE -> stop()
                else -> Unit
            }
        }
        lifecycle.addObserver(observer)
        onDispose { lifecycle.removeObserver(observer); stop() }
    }
}
