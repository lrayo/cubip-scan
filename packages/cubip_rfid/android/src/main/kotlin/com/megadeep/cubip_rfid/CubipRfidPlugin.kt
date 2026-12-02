@file:Suppress("MissingPermission")
package com.megadeep.cubip_rfid

import android.Manifest
import android.app.Activity
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.InputDevice
import android.view.KeyEvent
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.android.usbserial.client.AndroidUsbSerialClient
import com.android.usbserial.client.OnUsbSerialDeviceListener
import com.gg.reader.api.dal.GClient
import com.gg.reader.api.dal.communication.AndroidUsbHidClient
import com.gg.reader.api.dal.communication.BleBluetoothClient
import com.gg.reader.api.dal.communication.OnUsbHidDeviceListener
import com.gg.reader.api.protocol.gx.EnumG
import com.gg.reader.api.protocol.gx.LogBaseEpcInfo
import com.gg.reader.api.protocol.gx.MsgBaseGetPower
import com.gg.reader.api.protocol.gx.MsgBaseInventoryEpc
import com.gg.reader.api.protocol.gx.MsgBaseSetFreqRange
import com.gg.reader.api.protocol.gx.MsgBaseSetFrequency
import com.gg.reader.api.protocol.gx.MsgBaseSetPower
import com.gg.reader.api.protocol.gx.MsgBaseStop
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.util.Hashtable
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

class CubipRfidPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler,
    ActivityAware,
    PluginRegistry.RequestPermissionsResultListener,
    PluginRegistry.NewIntentListener {

    private lateinit var methods: MethodChannel
    private lateinit var events: EventChannel
    private lateinit var appContext: Context
    private var activity: Activity? = null
    private var eventSink: EventChannel.EventSink? = null

    private val mainHandler = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor()

    private val client = GClient()
    private var bleClient: BleBluetoothClient? = null
    private var usbSerialClient: AndroidUsbSerialClient? = null
    private var usbHidClient: AndroidUsbHidClient? = null
    private var usbKeyboardMode = false
    private var usbKeyboardDeviceId: Int? = null
    private var usbKeyboardInventoryActive = false
    private val usbKeyboardBuffer = StringBuilder()
    private val usbKeyboardFlushRunnable = Runnable { flushUsbKeyboardBuffer() }
    private val discoveredUsbSerial = mutableMapOf<String, AndroidUsbSerialClient>()
    private val discoveredUsbHid = mutableMapOf<String, AndroidUsbHidClient>()
    private var adapter: BluetoothAdapter? = null

    private val serviceUuid: UUID = UUID.fromString(SERVICE_UUID)
    private val notifyUuid: UUID = UUID.fromString(NOTIFY_UUID)
    private val writeUuid: UUID = UUID.fromString(WRITE_UUID)

    private val scanCallback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            val device = result.device ?: return
            val name = device.name ?: result.scanRecord?.deviceName ?: return
            if (name.isBlank()) return
            emit(
                mapOf(
                    "type" to "device",
                    "id" to device.address,
                    "name" to name,
                    "rssi" to result.rssi,
                ),
            )
        }

        override fun onScanFailed(errorCode: Int) {
            emit(mapOf("type" to "error", "message" to "El escaneo BLE falló ($errorCode)."))
        }
    }

    private val usbStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                UsbManager.ACTION_USB_DEVICE_ATTACHED -> scanUsbDevices()
                UsbManager.ACTION_USB_DEVICE_DETACHED -> {
                    val detached = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        intent.getParcelableExtra(UsbManager.EXTRA_DEVICE, UsbDevice::class.java)
                    } else {
                        @Suppress("DEPRECATION")
                        intent.getParcelableExtra(UsbManager.EXTRA_DEVICE)
                    }
                    val activeSerialId = runCatching { usbSerialClient?.usbDevice?.deviceId }.getOrNull()
                    val activeHidId = runCatching { usbHidClient?.usbDevice?.deviceId }.getOrNull()
                    val matchesKeyboard = usbKeyboardMode && (
                        detached == null ||
                            detached.deviceId == usbKeyboardDeviceId ||
                            (detached.vendorId == GEENFC_VID && detached.productId == GEENFC_PID)
                        )
                    val matchesActive = matchesKeyboard || if (detached != null) {
                        detached.deviceId == activeSerialId || detached.deviceId == activeHidId
                    } else {
                        usbSerialClient != null || usbHidClient != null
                    }
                    if (matchesActive) {
                        io.execute {
                            closeActiveTransports()
                            emit(
                                mapOf(
                                    "type" to "connection",
                                    "state" to "disconnected",
                                    "message" to "El lector USB se desconectó.",
                                ),
                            )
                        }
                    }
                }
            }
        }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        activeInstance = this
        methods = MethodChannel(binding.binaryMessenger, "cubip_rfid")
        events = EventChannel(binding.binaryMessenger, "cubip_rfid/events")
        methods.setMethodCallHandler(this)
        events.setStreamHandler(this)
        adapter = (appContext.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager).adapter
        bleClient = BleBluetoothClient(appContext).apply {
            setSERVER_UUID(serviceUuid)
            setNOTIFY_UUID(notifyUuid)
            setWRITE_UUID(writeUuid)
        }
        val usbFilter = IntentFilter().apply {
            addAction(UsbManager.ACTION_USB_DEVICE_ATTACHED)
            addAction(UsbManager.ACTION_USB_DEVICE_DETACHED)
        }
        ContextCompat.registerReceiver(
            appContext,
            usbStateReceiver,
            usbFilter,
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        client.onTagEpcLog = { _, info -> handleTag(info) }
        client.onTagEpcOver = { _, _ -> emit(mapOf("type" to "inventoryOver")) }
        client.onDisconnected = { _ ->
            emit(mapOf("type" to "connection", "state" to "disconnected", "message" to "El lector se desconectó."))
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        if (activeInstance === this) {
            activeInstance = null
        }
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        runCatching { appContext.unregisterReceiver(usbStateReceiver) }
        stopScanInternal()
        closeActiveTransports()
        io.shutdownNow()
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        eventSink = events
        if (events != null && hasAttachedUsbDevices()) {
            mainHandler.post { scanUsbDevices() }
        }
    }

    override fun onCancel(arguments: Any?) {
        eventSink = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "requestPermissions" -> requestPermissions(result)
            "startScan" -> {
                try {
                    startScanInternal()
                    result.success(null)
                } catch (e: Exception) {
                    result.error("scan", e.message, null)
                }
            }
            "stopScan" -> {
                stopScanInternal()
                result.success(null)
            }
            "connect" -> {
                val id = call.argument<String>("deviceId")
                if (id.isNullOrBlank()) {
                    result.error("args", "Falta el identificador del lector.", null)
                    return
                }
                io.execute {
                    try {
                        connectInternal(id)
                        mainHandler.post { result.success(null) }
                    } catch (e: Exception) {
                        mainHandler.post { result.error("connect", e.message, null) }
                    }
                }
            }
            "disconnect" -> io.execute {
                if (!usbKeyboardMode) {
                    runCatching { client.sendSynMsg(MsgBaseStop()) }
                }
                closeActiveTransports()
                emit(mapOf("type" to "connection", "state" to "disconnected"))
                mainHandler.post { result.success(null) }
            }
            "startInventory" -> io.execute {
                try {
                    if (usbKeyboardMode) {
                        clearUsbKeyboardBuffer()
                        usbKeyboardInventoryActive = true
                    } else {
                        startInventoryInternal()
                    }
                    mainHandler.post { result.success(null) }
                } catch (e: Exception) {
                    mainHandler.post { result.error("inventory", e.message, null) }
                }
            }
            "stopInventory" -> io.execute {
                usbKeyboardInventoryActive = false
                clearUsbKeyboardBuffer()
                if (!usbKeyboardMode) {
                    runCatching { client.sendSynMsg(MsgBaseStop()) }
                }
                mainHandler.post { result.success(null) }
            }
            "setPower" -> {
                val power = call.argument<Int>("power") ?: 26
                io.execute {
                    try {
                        if (!usbKeyboardMode) {
                            setPowerInternal(power)
                        }
                        mainHandler.post { result.success(null) }
                    } catch (e: Exception) {
                        mainHandler.post { result.error("power", e.message, null) }
                    }
                }
            }
            "getPower" -> io.execute {
                try {
                    val value = if (usbKeyboardMode) null else getPowerInternal()
                    mainHandler.post { result.success(value) }
                } catch (e: Exception) {
                    mainHandler.post { result.error("power", e.message, null) }
                }
            }
            "applyColombiaBand" -> io.execute {
                try {
                    if (!usbKeyboardMode) {
                        applyColombiaBandInternal()
                    }
                    mainHandler.post { result.success(null) }
                } catch (e: Exception) {
                    mainHandler.post { result.error("band", e.message, null) }
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun startScanInternal() {
        val usbCount = scanUsbDevices()
        val bluetooth = adapter
        var bleStarted = false
        if (bluetooth != null && bluetooth.isEnabled && hasPermissions()) {
            bluetooth.bluetoothLeScanner?.let { scanner ->
                scanner.startScan(scanCallback)
                bleStarted = true
            }
        }
        if (usbCount == 0 && !bleStarted) {
            if (!hasPermissions()) {
                throw IllegalStateException(
                    "No se detectó lector USB-OTG. Concede permisos de Bluetooth si usas lector BLE, o verifica el cable OTG.",
                )
            }
            if (bluetooth == null || !bluetooth.isEnabled) {
                throw IllegalStateException(
                    "No se detectó lector USB-OTG (verifica el cable/adaptador OTG y activa OTG en Ajustes del celular) y el Bluetooth está apagado.",
                )
            }
        }
    }

    private fun stopScanInternal() {
        runCatching { adapter?.bluetoothLeScanner?.stopScan(scanCallback) }
    }

    private fun scanUsbDevices(): Int {
        discoveredUsbSerial.clear()
        discoveredUsbHid.clear()
        val seenDeviceIds = mutableSetOf<Int>()
        val seenVidPid = mutableSetOf<Pair<Int, Int>>()
        var count = 0

        val serialDevices = runCatching {
            AndroidUsbSerialClient.getUsbDevicesMap(appContext)
        }.getOrNull().orEmpty()
        for ((key, serialClient) in serialDevices) {
            val dev = runCatching { serialClient.usbDevice }.getOrNull() ?: continue
            val id = "$USB_SERIAL_PREFIX$key"
            discoveredUsbSerial[id] = serialClient
            seenDeviceIds.add(dev.deviceId)
            seenVidPid.add(dev.vendorId to dev.productId)
            emit(
                mapOf(
                    "type" to "device",
                    "id" to id,
                    "name" to formatUsbName(dev, "USB Serial"),
                    "rssi" to 0,
                ),
            )
            count++
        }

        val hidDevices = runCatching {
            AndroidUsbHidClient.enumerate(appContext)
        }.getOrNull().orEmpty()
        for ((key, hidClient) in hidDevices) {
            val dev = runCatching { hidClient.usbDevice }.getOrNull() ?: continue
            if (!seenDeviceIds.add(dev.deviceId)) continue
            val id = "$USB_HID_PREFIX$key"
            discoveredUsbHid[id] = hidClient
            seenVidPid.add(dev.vendorId to dev.productId)
            emit(
                mapOf(
                    "type" to "device",
                    "id" to id,
                    "name" to formatUsbName(dev, "USB HID"),
                    "rssi" to 0,
                ),
            )
            count++
        }

        val cdcDevices = runCatching {
            AndroidUsbHidClient.enumerateCdc(appContext)
        }.getOrNull().orEmpty()
        for ((key, cdcClient) in cdcDevices) {
            val dev = runCatching { cdcClient.usbDevice }.getOrNull() ?: continue
            if (!seenDeviceIds.add(dev.deviceId)) continue
            val id = "${USB_HID_PREFIX}cdc:$key"
            discoveredUsbHid[id] = cdcClient
            seenVidPid.add(dev.vendorId to dev.productId)
            emit(
                mapOf(
                    "type" to "device",
                    "id" to id,
                    "name" to formatUsbName(dev, "USB CDC"),
                    "rssi" to 0,
                ),
            )
            count++
        }

        val usbManager = appContext.getSystemService(Context.USB_SERVICE) as? UsbManager
        val rawDevices = usbManager?.deviceList?.values.orEmpty()
        for (dev in rawDevices) {
            if (seenDeviceIds.contains(dev.deviceId)) continue
            var matched = false
            val isGeenfc = dev.vendorId == GEENFC_VID && dev.productId == GEENFC_PID
            val hasBootKeyboardInterface = (0 until dev.interfaceCount).any { idx ->
                val iface = dev.getInterface(idx)
                iface.interfaceClass == UsbConstants.USB_CLASS_HID && iface.interfaceProtocol == 1
            }
            val hasRawHidInterface = (0 until dev.interfaceCount).any { idx ->
                val iface = dev.getInterface(idx)
                iface.interfaceClass == UsbConstants.USB_CLASS_HID && iface.interfaceProtocol == 0
            }
            if (isGeenfc || hasBootKeyboardInterface) {
                val id = "$USB_KEYBOARD_PREFIX${dev.deviceId}"
                val name = if (isGeenfc) {
                    "Lector RFID Geenfc (USB Teclado)"
                } else {
                    formatUsbName(dev, "USB Teclado")
                }
                seenDeviceIds.add(dev.deviceId)
                seenVidPid.add(dev.vendorId to dev.productId)
                emit(
                    mapOf(
                        "type" to "device",
                        "id" to id,
                        "name" to name,
                        "rssi" to 0,
                    ),
                )
                count++
                matched = true
            } else if (hasRawHidInterface) {
                val customHid = runCatching {
                    AndroidUsbHidClient.enumerate(appContext, dev.vendorId, dev.productId)
                }.getOrNull().orEmpty()
                for ((k, hidClient) in customHid) {
                    val id = "${USB_HID_PREFIX}custom:${dev.deviceId}:$k"
                    discoveredUsbHid[id] = hidClient
                    seenDeviceIds.add(dev.deviceId)
                    seenVidPid.add(dev.vendorId to dev.productId)
                    emit(
                        mapOf(
                            "type" to "device",
                            "id" to id,
                            "name" to formatUsbName(dev, "USB HID"),
                            "rssi" to 0,
                        ),
                    )
                    count++
                    matched = true
                    break
                }
            }
            if (!matched) {
                val vid = "0x%04x".format(dev.vendorId)
                val pid = "0x%04x".format(dev.productId)
                val ifaces = (0 until dev.interfaceCount).joinToString(",") { idx ->
                    val iface = dev.getInterface(idx)
                    "${iface.interfaceClass}/${iface.interfaceProtocol}"
                }
                val label = dev.productName?.trim()?.takeIf { it.isNotEmpty() } ?: dev.deviceName
                emit(
                    mapOf(
                        "type" to "error",
                        "message" to "USB detectado sin driver serie/HID Geenfc: $label (VID=$vid, PID=$pid, ifaces=[$ifaces]).",
                    ),
                )
            }
        }

        for (devId in InputDevice.getDeviceIds()) {
            val inputDev = InputDevice.getDevice(devId) ?: continue
            if (inputDev.isVirtual) continue
            val isGeenfcInput = inputDev.vendorId == GEENFC_VID && inputDev.productId == GEENFC_PID
            if (!isGeenfcInput) {
                if (inputDev.keyboardType != InputDevice.KEYBOARD_TYPE_ALPHABETIC) continue
                if ((inputDev.sources and InputDevice.SOURCE_KEYBOARD) != InputDevice.SOURCE_KEYBOARD) continue
                val isExternal = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && inputDev.isExternal
                if (!isExternal) continue
            }
            if (inputDev.vendorId != 0 && seenVidPid.contains(inputDev.vendorId to inputDev.productId)) {
                continue
            }
            if (inputDev.vendorId != 0) {
                seenVidPid.add(inputDev.vendorId to inputDev.productId)
            }
            val id = "${USB_KEYBOARD_PREFIX}input_${inputDev.id}"
            val name = if (isGeenfcInput) {
                "Lector RFID Geenfc (USB Teclado)"
            } else {
                "${inputDev.name} (USB Teclado)"
            }
            emit(
                mapOf(
                    "type" to "device",
                    "id" to id,
                    "name" to name,
                    "rssi" to 0,
                ),
            )
            count++
        }

        return count
    }

    private fun formatUsbName(dev: UsbDevice, transport: String): String {
        val base = dev.productName?.trim()?.takeIf { it.isNotEmpty() }
            ?: dev.manufacturerName?.trim()?.takeIf { it.isNotEmpty() }
            ?: "Lector RFID"
        return "$base ($transport)"
    }

    private fun connectInternal(address: String) {
        stopScanInternal()
        closeActiveTransports()
        emit(mapOf("type" to "connection", "state" to "connecting"))
        when {
            address.startsWith(USB_KEYBOARD_PREFIX) -> {
                usbKeyboardMode = true
                usbKeyboardDeviceId = address.removePrefix(USB_KEYBOARD_PREFIX).toIntOrNull()
                emit(mapOf("type" to "connection", "state" to "connected"))
            }
            address.startsWith(USB_SERIAL_PREFIX) -> connectUsbSerial(address)
            address.startsWith(USB_HID_PREFIX) -> connectUsbHid(address)
            else -> connectBle(address)
        }
    }

    private fun connectBle(address: String) {
        val ble = bleClient ?: throw IllegalStateException("Cliente BLE no inicializado.")
        ble.setSERVER_UUID(serviceUuid)
        ble.setNOTIFY_UUID(notifyUuid)
        ble.setWRITE_UUID(writeUuid)
        if (!client.openBleBluetooth(address, 4000, ble)) {
            emit(
                mapOf(
                    "type" to "connection",
                    "state" to "disconnected",
                    "message" to "No se pudo abrir la conexión BLE.",
                ),
            )
            throw IllegalStateException("No se pudo abrir la conexión BLE.")
        }
        client.setSendHeartBeat(true)
        emit(mapOf("type" to "connection", "state" to "connected"))
    }

    private fun connectUsbSerial(id: String) {
        var serialClient = discoveredUsbSerial[id]
        if (serialClient == null) {
            scanUsbDevices()
            serialClient = discoveredUsbSerial[id]
        }
        val target = serialClient ?: throw IllegalStateException("Lector USB Serial no encontrado. Escanea de nuevo.")
        target.baudRate = DEFAULT_USB_BAUD_RATE
        val latch = CountDownLatch(1)
        val connected = AtomicBoolean(false)
        target.deviceListener = object : OnUsbSerialDeviceListener {
            override fun onDeviceConnected() {
                connected.set(true)
                latch.countDown()
            }

            override fun onDeviceConnectFailed() {
                connected.set(false)
                latch.countDown()
            }
        }
        val started = client.openAndroidUsbSerial(target)
        val completed = started && latch.await(USB_CONNECT_TIMEOUT_SECONDS, TimeUnit.SECONDS) && connected.get()
        if (!completed) {
            runCatching { client.close() }
            runCatching { target.close() }
            emit(
                mapOf(
                    "type" to "connection",
                    "state" to "disconnected",
                    "message" to "No se pudo abrir el lector USB Serial. Acepta el permiso USB e inténtalo de nuevo.",
                ),
            )
            throw IllegalStateException("No se pudo abrir el lector USB Serial.")
        }
        usbSerialClient = target
        client.setSendHeartBeat(true)
        emit(mapOf("type" to "connection", "state" to "connected"))
    }

    private fun connectUsbHid(id: String) {
        var hidClient = discoveredUsbHid[id]
        if (hidClient == null) {
            scanUsbDevices()
            hidClient = discoveredUsbHid[id]
        }
        val target = hidClient ?: throw IllegalStateException("Lector USB HID no encontrado. Escanea de nuevo.")
        val latch = CountDownLatch(1)
        val connected = AtomicBoolean(false)
        target.deviceListener = object : OnUsbHidDeviceListener {
            override fun onDeviceConnected(c: AndroidUsbHidClient?) {
                connected.set(true)
                latch.countDown()
            }

            override fun onDeviceConnectFailed(c: AndroidUsbHidClient?) {
                connected.set(false)
                latch.countDown()
            }
        }
        val started = client.openAndroidUsbHid(target)
        val completed = started && latch.await(USB_CONNECT_TIMEOUT_SECONDS, TimeUnit.SECONDS) && connected.get()
        if (!completed) {
            runCatching { client.close() }
            runCatching { target.close() }
            emit(
                mapOf(
                    "type" to "connection",
                    "state" to "disconnected",
                    "message" to "No se pudo abrir el lector USB HID. Acepta el permiso USB e inténtalo de nuevo.",
                ),
            )
            throw IllegalStateException("No se pudo abrir el lector USB HID.")
        }
        usbHidClient = target
        client.setSendHeartBeat(true)
        emit(mapOf("type" to "connection", "state" to "connected"))
    }

    private fun closeActiveTransports() {
        usbKeyboardMode = false
        usbKeyboardDeviceId = null
        usbKeyboardInventoryActive = false
        clearUsbKeyboardBuffer()
        runCatching { client.close() }
        runCatching { bleClient?.close() }
        runCatching { usbSerialClient?.close() }
        usbSerialClient = null
        runCatching { usbHidClient?.close() }
        usbHidClient = null
    }

    private fun hasAttachedUsbDevices(): Boolean {
        val usbManager = appContext.getSystemService(Context.USB_SERVICE) as? UsbManager
        if (usbManager?.deviceList?.isNotEmpty() == true) return true
        return InputDevice.getDeviceIds().any { devId ->
            val inputDev = InputDevice.getDevice(devId) ?: return@any false
            if (inputDev.isVirtual) return@any false
            if (inputDev.vendorId == GEENFC_VID && inputDev.productId == GEENFC_PID) return@any true
            inputDev.keyboardType == InputDevice.KEYBOARD_TYPE_ALPHABETIC &&
                (inputDev.sources and InputDevice.SOURCE_KEYBOARD) == InputDevice.SOURCE_KEYBOARD &&
                (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && inputDev.isExternal)
        }
    }

    private fun clearUsbKeyboardBuffer() {
        mainHandler.removeCallbacks(usbKeyboardFlushRunnable)
        synchronized(usbKeyboardBuffer) {
            usbKeyboardBuffer.clear()
        }
    }

    private fun onHardwareKeyEvent(event: KeyEvent): Boolean {
        if (!usbKeyboardMode || !usbKeyboardInventoryActive) return false
        when (event.keyCode) {
            KeyEvent.KEYCODE_BACK,
            KeyEvent.KEYCODE_HOME,
            KeyEvent.KEYCODE_VOLUME_UP,
            KeyEvent.KEYCODE_VOLUME_DOWN,
            KeyEvent.KEYCODE_POWER,
            KeyEvent.KEYCODE_APP_SWITCH,
            KeyEvent.KEYCODE_SHIFT_LEFT,
            KeyEvent.KEYCODE_SHIFT_RIGHT,
            KeyEvent.KEYCODE_CAPS_LOCK,
            KeyEvent.KEYCODE_CTRL_LEFT,
            KeyEvent.KEYCODE_CTRL_RIGHT,
            KeyEvent.KEYCODE_ALT_LEFT,
            KeyEvent.KEYCODE_ALT_RIGHT -> return false
            KeyEvent.KEYCODE_ENTER,
            KeyEvent.KEYCODE_NUMPAD_ENTER,
            KeyEvent.KEYCODE_TAB -> {
                if (event.action == KeyEvent.ACTION_DOWN) {
                    flushUsbKeyboardBuffer()
                }
                return true
            }
        }
        val uni = event.unicodeChar
        if (uni in 0x21..0x7E) {
            if (event.action == KeyEvent.ACTION_DOWN) {
                synchronized(usbKeyboardBuffer) {
                    usbKeyboardBuffer.append(uni.toChar())
                }
                mainHandler.removeCallbacks(usbKeyboardFlushRunnable)
                mainHandler.postDelayed(usbKeyboardFlushRunnable, 200L)
            }
            return true
        }
        return false
    }

    private fun flushUsbKeyboardBuffer() {
        mainHandler.removeCallbacks(usbKeyboardFlushRunnable)
        val epc = synchronized(usbKeyboardBuffer) {
            if (usbKeyboardBuffer.isEmpty()) return
            val value = usbKeyboardBuffer.toString().trim().uppercase()
            usbKeyboardBuffer.clear()
            value
        }
        if (epc.length >= 4) {
            emit(
                mapOf(
                    "type" to "read",
                    "epc" to epc,
                    "tid" to "",
                    "rssi" to -50,
                    "rssidBm" to -50,
                    "antenna" to 1,
                    "timestamp" to System.currentTimeMillis(),
                ),
            )
        }
    }

    private fun startInventoryInternal() {
        val msg = MsgBaseInventoryEpc()
        msg.antennaEnable = EnumG.AntennaNo_1
        msg.inventoryMode = EnumG.InventoryMode_Inventory
        client.sendSynMsg(msg)
        if (msg.rtCode.toInt() != 0) {
            throw IllegalStateException(msg.rtMsg ?: "El inventario no arrancó.")
        }
    }

    private fun setPowerInternal(power: Int) {
        val msg = MsgBaseSetPower()
        val table = Hashtable<Int, Int>()
        table[1] = power
        msg.dicPower = table
        client.sendSynMsg(msg)
        if (msg.rtCode.toInt() != 0) {
            throw IllegalStateException(msg.rtMsg ?: "No se pudo aplicar la potencia.")
        }
    }

    private fun getPowerInternal(): Int? {
        val msg = MsgBaseGetPower()
        client.sendSynMsg(msg)
        if (msg.rtCode.toInt() != 0) return null
        return msg.dicPower?.get(1)
    }

    private fun applyColombiaBandInternal() {
        val range = MsgBaseSetFreqRange()
        range.freqRangeIndex = FCC_RANGE_INDEX
        client.sendSynMsg(range)
        if (range.rtCode.toInt() != 0) {
            throw IllegalStateException(range.rtMsg ?: "No se pudo fijar la banda FCC.")
        }
        val freq = MsgBaseSetFrequency()
        freq.automatically = false
        freq.listFreqCursor = ArrayList(COLOMBIA_CURSORS)
        client.sendSynMsg(freq)
        if (freq.rtCode.toInt() != 0) {
            throw IllegalStateException(freq.rtMsg ?: "No se pudieron limitar los canales de Colombia.")
        }
    }

    private fun handleTag(info: LogBaseEpcInfo?) {
        if (info == null || info.result != 0) return
        val epc = info.epc ?: return
        if (epc.isBlank()) return
        val rssiDbm = info.rssidBm
        val rssi = if (rssiDbm != 0) rssiDbm else info.rssi
        val tid = info.tid
        emit(
            mapOf(
                "type" to "read",
                "epc" to epc,
                "tid" to (tid ?: ""),
                "rssi" to rssi,
                "rssidBm" to rssiDbm,
                "antenna" to info.antId,
                "timestamp" to System.currentTimeMillis(),
            ),
        )
    }

    private fun emit(event: Map<String, Any?>) {
        mainHandler.post { eventSink?.success(event) }
    }

    private fun hasPermissions(): Boolean {
        return requiredPermissions().all {
            ContextCompat.checkSelfPermission(appContext, it) == PackageManager.PERMISSION_GRANTED
        }
    }

    private fun requiredPermissions(): Array<String> {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
        } else {
            arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
        }
    }

    private var permissionResult: MethodChannel.Result? = null

    private fun requestPermissions(result: MethodChannel.Result) {
        if (hasPermissions()) {
            result.success(true)
            return
        }
        val act = activity
        if (act == null) {
            result.error("activity", "No hay una Activity para pedir permisos.", null)
            return
        }
        permissionResult = result
        ActivityCompat.requestPermissions(act, requiredPermissions(), PERMISSION_REQUEST)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode != PERMISSION_REQUEST) return false
        val ok = grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }
        permissionResult?.success(ok)
        permissionResult = null
        if (!ok && !hasAttachedUsbDevices()) {
            emit(mapOf("type" to "error", "message" to "Se necesitan permisos de Bluetooth para escanear lectores BLE."))
        }
        return true
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        binding.addRequestPermissionsResultListener(this)
        binding.addOnNewIntentListener(this)
    }

    override fun onNewIntent(intent: Intent): Boolean {
        if (intent.action == UsbManager.ACTION_USB_DEVICE_ATTACHED) {
            mainHandler.post { scanUsbDevices() }
        }
        return false
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        onAttachedToActivity(binding)
    }

    override fun onDetachedFromActivity() {
        activity = null
    }

    companion object {
        const val SERVICE_UUID = "0000fff0-0000-1000-8000-00805f9b34fb"
        const val NOTIFY_UUID = "0000fff1-0000-1000-8000-00805f9b34fb"
        const val WRITE_UUID = "0000fff2-0000-1000-8000-00805f9b34fb"
        const val FCC_RANGE_INDEX = 3
        const val PERMISSION_REQUEST = 0xC0B1
        const val USB_SERIAL_PREFIX = "usb-serial:"
        const val USB_HID_PREFIX = "usb-hid:"
        const val USB_KEYBOARD_PREFIX = "usb-kbd:"
        const val USB_CONNECT_TIMEOUT_SECONDS = 30L
        const val DEFAULT_USB_BAUD_RATE = 115200
        const val GEENFC_VID = 0x03EB
        const val GEENFC_PID = 0x2421

        // Cursores de FrequencyUtils.indexGetFre(3) entre 915 y 928 MHz (índices 25..49).
        val COLOMBIA_CURSORS: List<Int> = (25..49).toList()

        @Volatile
        private var activeInstance: CubipRfidPlugin? = null

        @JvmStatic
        fun dispatchHardwareKeyEvent(event: KeyEvent): Boolean {
            return activeInstance?.onHardwareKeyEvent(event) ?: false
        }
    }
}
