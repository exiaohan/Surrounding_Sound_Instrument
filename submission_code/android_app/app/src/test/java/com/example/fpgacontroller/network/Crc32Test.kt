package com.example.fpgacontroller.network

import org.junit.Assert.assertEquals
import org.junit.Test

class Crc32Test {
    @Test
    fun usesIeeeCrc32ForWifiPayloads() {
        assertEquals(0xCBF43926L, EspApiClient.crc32("123456789".toByteArray(Charsets.US_ASCII)))
        assertEquals(0L, EspApiClient.crc32(byteArrayOf()))
    }
}
