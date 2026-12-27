package com.example.fpgacontroller

import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.SystemBarStyle
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import com.example.fpgacontroller.ui.ControllerScreen
import com.example.fpgacontroller.ui.theme.FPGAControllerTheme

class MainActivity : ComponentActivity() {
    private lateinit var controller: Controller
    private var pendingExportId: String? = null

    private val permissionRequest = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        if (::controller.isInitialized) controller.onPermissionResult()
    }

    private val midiPicker = registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        uri?.let(controller::importMidi)
    }

    private val wavExporter = registerForActivityResult(ActivityResultContracts.CreateDocument("audio/wav")) { uri: Uri? ->
        val recordingId = pendingExportId
        pendingExportId = null
        if (uri != null && recordingId != null) controller.exportRecordingTo(recordingId, uri)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        pendingExportId = savedInstanceState?.getString(STATE_PENDING_EXPORT)
        // Theme follows the system light/dark setting; bar icons follow it too.
        enableEdgeToEdge(
            statusBarStyle = SystemBarStyle.auto(android.graphics.Color.TRANSPARENT, android.graphics.Color.TRANSPARENT),
            navigationBarStyle = SystemBarStyle.auto(android.graphics.Color.TRANSPARENT, android.graphics.Color.TRANSPARENT),
        )
        controller = (lastCustomNonConfigurationInstance as? Controller)
            ?: Controller(context = applicationContext)
        controller.attachHost(
            owner = this,
            requestMidiPicker = { midiPicker.launch(arrayOf("audio/midi", "audio/x-midi", "application/octet-stream", "*/*")) },
            requestPermissions = { permissions -> permissionRequest.launch(permissions.toTypedArray()) },
            requestWavExport = { recordingId, fileName ->
                pendingExportId = recordingId
                wavExporter.launch(fileName)
            }
        )
        setContent {
            FPGAControllerTheme {
                val state by controller.state.collectAsState()
                ControllerScreen(state = state, actions = controller)
            }
        }
        controller.start()
    }

    override fun onDestroy() {
        if (::controller.isInitialized) {
            controller.detachHost(this)
            if (isFinishing && !isChangingConfigurations) controller.close()
        }
        super.onDestroy()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putString(STATE_PENDING_EXPORT, pendingExportId)
        super.onSaveInstanceState(outState)
    }

    override fun onRetainCustomNonConfigurationInstance(): Any? = if (::controller.isInitialized) controller else null

    companion object { private const val STATE_PENDING_EXPORT = "pending_export_recording" }
}
