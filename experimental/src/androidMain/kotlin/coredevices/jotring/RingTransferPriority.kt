package coredevices.jotring

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.wtlp.haversinesatellitelibrary.HaversineException
import com.wtlp.haversinesatellitelibrary.HaversineSatellite
import com.wtlp.haversinesatellitelibrary.operations.HaversineCollectionTransferCallback
import com.wtlp.haversinesatellitelibrary.operations.TelestoStoredCollectionIndexes
import coredevices.haversine.KMPHaversineSatelliteManager

/** Haversine owns all audio I/O. This client adjusts only the parameters of its existing BLE link. */
@SuppressLint("MissingPermission")
internal class RingTransferPriority(private val context: Context) {
    private val main = Handler(Looper.getMainLooper())
    private var link: BluetoothGatt? = null
    private var lastIndex = -1
    private var highPriority = false
    private val expire = Runnable { finish() }

    fun install(manager: KMPHaversineSatelliteManager) {
        val original = manager.environment.transferDelegate
        manager.environment.transferDelegate = object : HaversineCollectionTransferCallback by original {
            override fun willTransferCollectionsInRange(range: TelestoStoredCollectionIndexes, ring: HaversineSatellite) {
                if (range.rangeStart < range.rangeEnd) main.post { begin(ring.id.rawValue, range.rangeEnd - 1) }
                original.willTransferCollectionsInRange(range, ring)
            }

            override fun collectionTransferDidFinish(bytes: ByteArray, index: Int, ring: HaversineSatellite) {
                main.post { if (index == lastIndex) finish() else if (link != null) renew() }
                original.collectionTransferDidFinish(bytes, index, ring)
            }

            override fun collectionTransferDidFail(error: HaversineException?, index: Int, ring: HaversineSatellite) {
                main.post { finish() }
                original.collectionTransferDidFail(error, index, ring)
            }
        }
    }

    private val callback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
            main.post {
                if (link !== gatt) return@post
                if (status != BluetoothGatt.GATT_SUCCESS || newState == BluetoothProfile.STATE_DISCONNECTED) {
                    finish()
                } else if (newState == BluetoothProfile.STATE_CONNECTED && !highPriority) {
                    highPriority = runCatching { gatt.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_HIGH) }.getOrDefault(false)
                    Log.d("JotringTransfer", "High priority request accepted: $highPriority")
                }
            }
        }
    }

    private fun begin(id: String, end: Int) {
        if (link == null) {
            val bluetooth = context.getSystemService(BluetoothManager::class.java)
            link = runCatching {
                val device = bluetooth.getConnectedDevices(BluetoothProfile.GATT)
                    .firstOrNull { it.address.replace(":", "").equals(id.replace(":", ""), true) }
                device?.connectGatt(context, false, callback, BluetoothDevice.TRANSPORT_LE)
            }.getOrNull() ?: return
        }
        lastIndex = end
        renew()
    }

    private fun renew() {
        main.removeCallbacks(expire)
        main.postDelayed(expire, 10_000)
    }

    private fun finish() {
        main.removeCallbacks(expire)
        val current = link ?: return
        link = null
        if (highPriority) runCatching { current.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_BALANCED) }
        highPriority = false
        lastIndex = -1
        runCatching { current.close() }
    }
}
