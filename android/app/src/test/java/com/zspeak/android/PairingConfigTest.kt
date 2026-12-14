package com.zspeak.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PairingConfigTest {
    @Test
    fun audioDestinationHidesCredentialsPathAndParameters() {
        val config = PairingConfig("https://user:secret@host.example:8443/path?token=private#key", "token")
        assertEquals("host.example:8443", config.audioDestination)
        assertEquals("https://host.example:8443", config.displayOrigin)
        assertEquals("host.example", PairingConfig("https://host.example", "secret").audioDestination)
    }


    @Test
    fun parseAndRoundTripValidUri() {
        val raw = "  zspeak://pair?url=http%3A%2F%2F100.64.1.2%3A48731&token=tok_abc123  "
        val parsed = PairingConfig.parse(raw)
        assertNotNull(parsed)
        assertEquals("http://100.64.1.2:48731", parsed!!.normalizedBaseUrl)
        assertEquals("tok_abc123", parsed.cleanToken)
        assertTrue(parsed.isValid)

        val roundTrip = PairingConfig.parse(parsed.toPairingUri())
        assertEquals(parsed, roundTrip)
    }

    @Test
    fun rejectsInvalidPairingInputs() {
        assertNull(PairingConfig.parse(""))
        assertNull(PairingConfig.parse("https://example.com"))
        assertNull(PairingConfig.parse("zspeak://pair?url=ftp://1.2.3.4&token=abc"))
        assertNull(PairingConfig.parse("zspeak://pair?url=http://127.0.0.1:48731&token="))

        assertFalse(PairingConfig("http://127.0.0.1:48731", "").isValid)
        assertFalse(PairingConfig("ftp://127.0.0.1:48731", "tok").isValid)
    }

    @Test
    fun supportsHttpsCustomPortVpsUri() {
        val raw = "zspeak://pair?url=https%3A%2F%2Fzspeak.barberon.zandonais.com%3A8444&token=tok_vps"
        val parsed = PairingConfig.parse(raw)
        assertNotNull(parsed)
        assertEquals("https://zspeak.barberon.zandonais.com:8444", parsed!!.normalizedBaseUrl)
        assertEquals("tok_vps", parsed.cleanToken)
        assertTrue(parsed.isValid)

        val roundTrip = PairingConfig.parse(parsed.toPairingUri())
        assertEquals(parsed, roundTrip)
    }

    @Test
    fun autoRecordOnOpenDefaultsToFalse() {
        assertFalse(PairingStore.DEFAULT_AUTO_RECORD_ON_OPEN)
    }
}
