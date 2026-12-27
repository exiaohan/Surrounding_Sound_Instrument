package com.example.fpgacontroller.device

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.MacAddress
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.location.LocationManager
import android.provider.Settings
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSpecifier
import android.os.Build
import android.os.PatternMatcher
import android.os.SystemClock
import android.util.Log
import androidx.core.content.ContextCompat
import com.example.fpgacontroller.network.DeviceInfo
import com.example.fpgacontroller.network.EspApiClient
import com.example.fpgacontroller.network.NetworkProvider
import com.example.fpgacontroller.network.ProtocolException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.coroutines.resume

data class DeviceCandidate(
    val id: String,
    val ssid: String,
    val bssid: String,
    val rssiDbm: Int,
    val lastSeenMs: Long,
)

data class ConnectedDevice(val candidate: DeviceCandidate, val info: DeviceInfo, val network: Network)

sealed interface DeviceState {
    data object Idle : DeviceState
    data object Scanning : DeviceState
    data class Candidates(val items: List<DeviceCandidate>, val updatedAtMs: Long, val usingCachedResults: Boolean) : DeviceState
    data class PermissionRequired(val permissionNames: List<String>) : DeviceState
    data class Connecting(val candidate: DeviceCandidate) : DeviceState
    data class Connected(val device: ConnectedDevice) : DeviceState
    data class Lost(val previous: ConnectedDevice?, val reason: String) : DeviceState
    data class Failed(val message: String) : DeviceState
}

sealed interface ScanOutcome {
    data class Found(val candidates: List<DeviceCandidate>, val cached: Boolean) : ScanOutcome
    data class PermissionRequired(val permissionNames: List<String>) : ScanOutcome
    data object LocationServicesDisabled : ScanOutcome
    data class Failed(val reason: String) : ScanOutcome
}

sealed interface DeviceConnectResult {
    data class Connected(val device: ConnectedDevice) : DeviceConnectResult
    data class PermissionRequired(val permissionNames: List<String>) : DeviceConnectResult
    data class AwaitingSystemSettings(val candidate: DeviceCandidate) : DeviceConnectResult
    data object UserCancelled : DeviceConnectResult
    data class Failed(val reason: String) : DeviceConnectResult
}

class WifiDeviceRepository(context: Context) : NetworkProvider {
    private val appContext = context.applicationContext
    private val wifi = appContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
    private val connectivity = appContext.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private val mutableState = MutableStateFlow<DeviceState>(DeviceState.Idle)
    val state: StateFlow<DeviceState> = mutableState.asStateFlow()
    private val callbackScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    @Volatile private var callback: ConnectivityManager.NetworkCallback? = null
    private var candidateForConnection: DeviceCandidate? = null
    @Volatile private var selectedNetwork: Network? = null
    @Volatile private var connectedDevice: ConnectedDevice? = null
    private val attemptLock = Any()
    private val attemptIds = AtomicLong(0L)
    @Volatile private var activeAttempt: ConnectionAttempt? = null

    private class ConnectionAttempt(
        val id: Long,
        val networkCallback: ConnectivityManager.NetworkCallback,
        val finish: (DeviceConnectResult) -> Unit,
        val completed: AtomicBoolean = AtomicBoolean(false),
    )

    override fun currentNetwork(): Network? = selectedNetwork

    fun scanPermissionNames(): List<String> = if (Build.VERSION.SDK_INT >= 33) emptyList()
        else listOf(Manifest.permission.ACCESS_FINE_LOCATION).filterNot(::isGranted)

    fun connectPermissionNames(): List<String> = buildList {
        if (Build.VERSION.SDK_INT >= 33) add("android.permission.NEARBY_WIFI_DEVICES")
        else add(Manifest.permission.ACCESS_FINE_LOCATION)
        if (Build.VERSION.SDK_INT >= 37) add("android.permission.ACCESS_LOCAL_NETWORK")
    }.filterNot(::isGranted)

    fun openLocationSettingsIntent(): Intent = Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS)

    suspend fun scan(): ScanOutcome = withContext(Dispatchers.IO) {
        if (Build.VERSION.SDK_INT >= 33) {
            val reason = "Android 13 及以上请使用系统附近 Wi-Fi 选择器连接设备"
            mutableState.value = DeviceState.Failed(reason)
            return@withContext ScanOutcome.Failed(reason)
        }
        val missing = scanPermissionNames()
        if (missing.isNotEmpty()) {
            mutableState.value = DeviceState.PermissionRequired(missing)
            return@withContext ScanOutcome.PermissionRequired(missing)
        }
        val location = appContext.getSystemService(Context.LOCATION_SERVICE) as LocationManager
        val locationEnabled = if (Build.VERSION.SDK_INT >= 28) location.isLocationEnabled
        else @Suppress("DEPRECATION") (location.isProviderEnabled(LocationManager.GPS_PROVIDER) || location.isProviderEnabled(LocationManager.NETWORK_PROVIDER))
        if (!locationEnabled) {
            mutableState.value = DeviceState.Failed("系统定位服务已关闭")
            return@withContext ScanOutcome.LocationServicesDisabled
        }
        mutableState.value = DeviceState.Scanning
        val freshSignal = try { awaitScan() } catch (_: Exception) { false }
        val list = runCatching { wifi.scanResults }.getOrElse {
            mutableState.value = DeviceState.Failed("无法读取 Wi-Fi 扫描结果")
            return@withContext ScanOutcome.Failed("无法读取 Wi-Fi 扫描结果")
        }
        val now = System.currentTimeMillis()
        val matches = list.asSequence()
            .filter { it.SSID.startsWith(DEVICE_PREFIX) && it.SSID.length > DEVICE_PREFIX.length }
            .map { result ->
                val suffix = result.SSID.removePrefix(DEVICE_PREFIX)
                DeviceCandidate(
                    id = suffix,
                    ssid = result.SSID,
                    bssid = result.BSSID.orEmpty(),
                    rssiDbm = result.level,
                    lastSeenMs = if (result.timestamp > 0L) now - ((SystemClock.elapsedRealtimeNanos() / 1000L - result.timestamp).coerceAtLeast(0L) / 1000L) else now,
                )
            }
            .distinctBy { it.bssid.ifBlank { it.ssid } }
            .sortedByDescending { it.rssiDbm }
            .toList()
        mutableState.value = DeviceState.Candidates(matches, now, !freshSignal)
        ScanOutcome.Found(matches, !freshSignal)
    }

    /** Android 13+ delegates nearby AP discovery and selection to the system Wi-Fi picker. */
    suspend fun discoverAndConnect(password: String = DEFAULT_HOTSPOT_PASSWORD): DeviceConnectResult {
        if (Build.VERSION.SDK_INT < 33) {
            val outcome = scan()
            val candidates = when (outcome) {
                is ScanOutcome.Found -> outcome.candidates
                is ScanOutcome.PermissionRequired -> return DeviceConnectResult.PermissionRequired(outcome.permissionNames)
                is ScanOutcome.Failed -> return DeviceConnectResult.Failed(outcome.reason)
                ScanOutcome.LocationServicesDisabled -> return DeviceConnectResult.Failed("请开启系统定位服务后重试附近设备扫描")
            }
            if (candidates.isEmpty()) return DeviceConnectResult.Failed("未发现设备热点，请确认设备已开启")
            if (candidates.size > 1) return DeviceConnectResult.Failed("发现多个设备，请从附近设备列表选择目标")
            return connect(candidates.single(), password)
        }
        val missing = connectPermissionNames()
        if (missing.isNotEmpty()) {
            mutableState.value = DeviceState.PermissionRequired(missing)
            return DeviceConnectResult.PermissionRequired(missing)
        }
        val specifier = try {
            WifiNetworkSpecifier.Builder()
                .setSsidPattern(PatternMatcher(DEVICE_PREFIX, PatternMatcher.PATTERN_PREFIX))
                .setWpa2Passphrase(password)
                .build()
        } catch (_: SecurityException) {
            return failResult("缺少连接附近 Wi-Fi 所需的权限")
        } catch (_: Exception) {
            return failResult("无法创建设备 Wi-Fi 连接请求")
        }
        return requestAndVerify(specifier, expectedCandidate = null)
    }

    suspend fun connect(candidate: DeviceCandidate, password: String = DEFAULT_HOTSPOT_PASSWORD): DeviceConnectResult {
        val missing = connectPermissionNames()
        if (missing.isNotEmpty()) {
            mutableState.value = DeviceState.PermissionRequired(missing)
            return DeviceConnectResult.PermissionRequired(missing)
        }
        if (Build.VERSION.SDK_INT < 29) {
            cancelConnection()
            candidateForConnection = candidate
            mutableState.value = DeviceState.Connecting(candidate)
            return DeviceConnectResult.AwaitingSystemSettings(candidate)
        }
        val specifier = try {
            WifiNetworkSpecifier.Builder().setSsid(candidate.ssid).setWpa2Passphrase(password).apply {
                if (candidate.bssid.isNotBlank()) setBssid(MacAddress.fromString(candidate.bssid))
            }.build()
        } catch (_: SecurityException) {
            return failResult("缺少连接附近 Wi-Fi 所需的权限")
        } catch (_: Exception) {
            return failResult("无法创建设备 Wi-Fi 连接请求")
        }
        return requestAndVerify(specifier, candidate)
    }

    private suspend fun requestAndVerify(
        specifier: WifiNetworkSpecifier,
        expectedCandidate: DeviceCandidate?,
    ): DeviceConnectResult {
        cancelConnection()
        val placeholder = expectedCandidate ?: DeviceCandidate("", DEVICE_PREFIX, "", 0, System.currentTimeMillis())
        candidateForConnection = expectedCandidate
        mutableState.value = DeviceState.Connecting(placeholder)
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            .setNetworkSpecifier(specifier)
            .build()
        var attemptRef: ConnectionAttempt? = null
        return try {
            val result = withTimeoutOrNull(CONNECT_TIMEOUT_MS) {
                suspendCancellableCoroutine<DeviceConnectResult> { continuation ->
                    lateinit var attempt: ConnectionAttempt
                    val networkCallback = object : ConnectivityManager.NetworkCallback() {
                        override fun onAvailable(network: Network) {
                            if (!isAttemptCurrent(attempt)) return
                            selectedNetwork = network
                            callbackScope.launch {
                                try {
                                    val info = EspApiClient(this@WifiDeviceRepository).getInfo()
                                    if (expectedCandidate != null && info.deviceId != expectedCandidate.id) {
                                        failAttempt(attempt, "所选热点与设备编号不一致")
                                        return@launch
                                    }
                                    if (info.deviceName != "$DEVICE_PREFIX${info.deviceId}") {
                                        failAttempt(attempt, "设备热点名称与设备编号不一致，请检查设备软件版本")
                                        return@launch
                                    }
                                    if (!isAttemptCurrent(attempt) || selectedNetwork != network) return@launch
                                    val candidate = expectedCandidate ?: DeviceCandidate(
                                        id = info.deviceId,
                                        ssid = info.deviceName,
                                        bssid = "",
                                        rssiDbm = 0,
                                        lastSeenMs = System.currentTimeMillis(),
                                    )
                                    succeedAttempt(attempt, ConnectedDevice(candidate, info, network))
                                } catch (e: Exception) {
                                    failAttempt(attempt, friendlyConnectionError(e))
                                }
                            }
                        }

                        override fun onLost(network: Network) {
                            if (callback !== this || selectedNetwork != network) return
                            selectedNetwork = null
                            val current = activeAttempt
                            if (current != null && current.networkCallback === this) {
                                failAttempt(current, "连接过程中设备 Wi-Fi 已断开，请重试")
                            } else {
                                val previous = connectedDevice
                                connectedDevice = null
                                mutableState.value = DeviceState.Lost(previous, "设备 Wi-Fi 连接已断开")
                            }
                        }

                        override fun onUnavailable() {
                            if (callback === this) failAttempt(attempt, "附近没有可连接的设备热点，或系统请求未完成；可重试")
                        }
                    }
                    attempt = ConnectionAttempt(attemptIds.incrementAndGet(), networkCallback, finish = { value ->
                        if (continuation.isActive) continuation.resume(value)
                    })
                    attemptRef = attempt
                    synchronized(attemptLock) {
                        callback = networkCallback
                        activeAttempt = attempt
                    }
                    continuation.invokeOnCancellation { abandonAttempt(attempt) }
                    try {
                        connectivity.requestNetwork(request, networkCallback, CONNECT_TIMEOUT_MS.toInt())
                    } catch (e: SecurityException) {
                        Log.w(TAG, "Device Wi-Fi network request was denied", e)
                        failAttempt(attempt, "系统没有允许连接设备，请确认附近设备权限后重试")
                    } catch (_: Exception) {
                        failAttempt(attempt, "Android 无法启动设备 Wi-Fi 连接请求")
                    }
                }
            }
            if (result == null) {
                mutableState.value = DeviceState.Failed("连接设备超时，请重试")
                DeviceConnectResult.Failed("连接设备超时，请重试")
            } else result
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            attemptRef?.let(::abandonAttempt)
            throw cancelled
        } catch (_: Exception) {
            attemptRef?.let { failAttempt(it, "设备 Wi-Fi 连接失败，请检查权限并重试") }
            DeviceConnectResult.Failed("设备 Wi-Fi 连接失败，请检查权限并重试")
        }
    }

    private fun isAttemptCurrent(attempt: ConnectionAttempt): Boolean = synchronized(attemptLock) {
        activeAttempt === attempt && attemptIds.get() == attempt.id && callback === attempt.networkCallback
    }

    private fun succeedAttempt(attempt: ConnectionAttempt, device: ConnectedDevice) {
        val accepted = synchronized(attemptLock) {
            if (activeAttempt !== attempt || attemptIds.get() != attempt.id || !attempt.completed.compareAndSet(false, true)) false
            else {
                activeAttempt = null
                candidateForConnection = device.candidate
                connectedDevice = device
                selectedNetwork = device.network
                mutableState.value = DeviceState.Connected(device)
                true
            }
        }
        if (accepted) attempt.finish(DeviceConnectResult.Connected(device))
    }

    private fun failAttempt(attempt: ConnectionAttempt, reason: String) {
        val failed = synchronized(attemptLock) {
            if (activeAttempt !== attempt || attemptIds.get() != attempt.id || !attempt.completed.compareAndSet(false, true)) false
            else {
                activeAttempt = null
                if (callback === attempt.networkCallback) callback = null
                selectedNetwork = null
                connectedDevice = null
                candidateForConnection = null
                mutableState.value = DeviceState.Failed(reason)
                true
            }
        }
        if (failed) {
            runCatching { connectivity.unregisterNetworkCallback(attempt.networkCallback) }
            attempt.finish(DeviceConnectResult.Failed(reason))
        }
    }

    private fun abandonAttempt(attempt: ConnectionAttempt) {
        val abandoned = synchronized(attemptLock) {
            if (activeAttempt !== attempt || attemptIds.get() != attempt.id) false
            else {
                activeAttempt = null
                if (callback === attempt.networkCallback) callback = null
                selectedNetwork = null
                connectedDevice = null
                candidateForConnection = null
                mutableState.value = DeviceState.Idle
                true
            }
        }
        if (abandoned) runCatching { connectivity.unregisterNetworkCallback(attempt.networkCallback) }
    }

    /** Completes an in-flight request immediately; the system picker can then be opened again. */
    fun cancelConnection() {
        val pending = synchronized(attemptLock) {
            attemptIds.incrementAndGet()
            val current = activeAttempt
            activeAttempt = null
            val currentCallback = callback
            callback = null
            selectedNetwork = null
            connectedDevice = null
            candidateForConnection = null
            mutableState.value = DeviceState.Idle
            current to currentCallback
        }
        pending.second?.let { runCatching { connectivity.unregisterNetworkCallback(it) } }
        pending.first?.let { attempt ->
            if (attempt.completed.compareAndSet(false, true)) attempt.finish(DeviceConnectResult.UserCancelled)
        }
    }

    private fun failResult(reason: String): DeviceConnectResult.Failed {
        mutableState.value = DeviceState.Failed(reason)
        return DeviceConnectResult.Failed(reason)
    }

    private fun friendlyConnectionError(error: Exception): String = when {
        error is SecurityException -> "缺少连接设备所需的 Wi-Fi 或本地网络权限"
        error is ProtocolException && error.code in setOf("INFO_INVALID", "INFO_CAPABILITIES_MISSING") -> "设备软件版本不兼容，请更新后重试"
        error is ProtocolException && error.code == "DEVICE_ID_MISMATCH" -> "设备热点与设备编号不匹配"
        error is java.io.IOException -> "无法访问设备，请确认热点连接后重试"
        else -> "无法验证设备身份，请检查设备软件版本与 Wi-Fi 连接"
    }
    suspend fun verifyCurrentConnection(): DeviceConnectResult = withContext(Dispatchers.IO) {
        val candidate = candidateForConnection
            ?: return@withContext DeviceConnectResult.Failed("尚未选择设备热点")
        val currentSsid = wifi.connectionInfo?.ssid?.trim('"').orEmpty()
        if (currentSsid != candidate.ssid) return@withContext DeviceConnectResult.Failed("手机尚未连接所选设备热点")
        val network = findWifiNetwork() ?: return@withContext DeviceConnectResult.Failed("未找到当前 Wi-Fi 网络句柄")
        selectedNetwork = network
        try {
            val info = EspApiClient(this@WifiDeviceRepository).getInfo()
            if (info.deviceId != candidate.id || info.deviceName != "$DEVICE_PREFIX${info.deviceId}") return@withContext DeviceConnectResult.Failed("设备热点与设备编号不一致，请检查设备软件版本")
            val connected = ConnectedDevice(candidate, info, network)
            connectedDevice = connected
            mutableState.value = DeviceState.Connected(connected)
            DeviceConnectResult.Connected(connected)
        } catch (e: Exception) {
            DeviceConnectResult.Failed(friendlyConnectionError(e))
        }
    }

    fun disconnect() = cancelConnection()

    private fun isGranted(permission: String): Boolean =
        ContextCompat.checkSelfPermission(appContext, permission) == PackageManager.PERMISSION_GRANTED

    private suspend fun awaitScan(): Boolean {
        val received = withTimeoutOrNull(SCAN_WAIT_MS) {
            suspendCancellableCoroutine { continuation ->
                val receiver = object : BroadcastReceiver() {
                    override fun onReceive(context: Context?, intent: Intent?) {
                        if (continuation.isActive) continuation.resume(intent?.getBooleanExtra(WifiManager.EXTRA_RESULTS_UPDATED, false) == true)
                        runCatching { appContext.unregisterReceiver(this) }
                    }
                }
                val filter = IntentFilter(WifiManager.SCAN_RESULTS_AVAILABLE_ACTION)
                if (Build.VERSION.SDK_INT >= 33) appContext.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
                else @Suppress("DEPRECATION") appContext.registerReceiver(receiver, filter)
                continuation.invokeOnCancellation { runCatching { appContext.unregisterReceiver(receiver) } }
                val started = runCatching { wifi.startScan() }.getOrDefault(false)
                if (!started && continuation.isActive) {
                    continuation.resume(false)
                    runCatching { appContext.unregisterReceiver(receiver) }
                }
            }
        }
        return received == true
    }

    @Suppress("DEPRECATION")
    private fun findWifiNetwork(): Network? = connectivity.allNetworks.firstOrNull { network ->
        connectivity.getNetworkInfo(network)?.type == ConnectivityManager.TYPE_WIFI
    }

    companion object {
        private const val TAG = "WifiDeviceRepository"
        const val DEVICE_PREFIX = "FPGA_DEVICE_"
        const val DEFAULT_HOTSPOT_PASSWORD = "12345678"
        private const val SCAN_WAIT_MS = 4500L
        private const val CONNECT_TIMEOUT_MS = 45_000L
    }
}
