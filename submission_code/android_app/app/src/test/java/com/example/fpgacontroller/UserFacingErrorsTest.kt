package com.example.fpgacontroller

import com.example.fpgacontroller.network.ProtocolException
import com.example.fpgacontroller.midi.MidiParseException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.IOException

class UserFacingErrorsTest {
    @Test fun permissionFailureHidesAndroidExceptionDetails() {
        val raw = "com.example.fpgacontroller not granted android.permission.CHANGE_NETWORK_STATE or WRITE_SETTINGS"
        val text = UserFacingErrors.message(SecurityException(raw), "无法连接设备。")
        assertTrue(text.contains("权限"))
        assertFalse(text.contains("android.permission"))
        assertFalse(text.contains("com.example"))
        assertFalse(text.contains("WRITE_SETTINGS"))
    }

    @Test fun unknownFailureUsesOnlyTheFriendlyFallback() {
        assertEquals("操作没有完成，请重试。", UserFacingErrors.message(
            IllegalStateException("java.internal.StackTrace.secret"), "操作没有完成，请重试。"))
    }

    @Test fun incompatibleFirmwareHasAnActionableMessage() {
        val protocol = UserFacingErrors.message(ProtocolException("INFO_INVALID", "{raw malformed JSON}"), "无法连接。")
        assertTrue(protocol.contains("软件版本"))
        assertFalse(protocol.contains("JSON"))
        val connection = UserFacingErrors.deviceFailure("设备软件版本协议不兼容", "连接失败。")
        assertTrue(connection.contains("更新"))
        assertFalse(connection.contains("ESP"))
        assertFalse(connection.contains("FPGA"))
    }

    @Test fun localFileFailureIsNotReportedAsAWifiOutage() {
        val hint = "录音导出失败，请检查保存位置。"
        assertEquals(hint, UserFacingErrors.message(IOException("/private/data/file unavailable"), hint))
    }

    @Test fun networkFailureDoesNotRevealRawSocketDetails() {
        val text = UserFacingErrors.message(IOException("failed 192.168.4.1:80 ECONNREFUSED"), "操作失败。")
        assertTrue(text.contains("连接"))
        assertFalse(text.contains("192.168"))
        assertFalse(text.contains("ECONN"))
    }

    @Test fun unsafeMidiRoutingHasAnActionableError() {
        val reason = "通道状态冲突，无法安全合并，请减少独立通道。"
        assertEquals(reason, UserFacingErrors.message(MidiParseException(reason), "MIDI 无法解析。"))
        assertEquals("MIDI 无法解析。", UserFacingErrors.message(
            MidiParseException("Truncated track at private/path.mid"), "MIDI 无法解析。"))
    }

}
