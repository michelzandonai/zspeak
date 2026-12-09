package com.zspeak.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Base64

/** Implementação in-memory de [KeyValueStore] para testes JUnit sem depender do framework Android. */
internal class InMemoryKeyValueStore : KeyValueStore {
    val data = linkedMapOf<String, Any>()

    override fun getString(key: String, defaultValue: String?): String? =
        (data[key] as? String) ?: defaultValue

    override fun getBoolean(key: String, defaultValue: Boolean): Boolean =
        (data[key] as? Boolean) ?: defaultValue

    override fun getInt(key: String, defaultValue: Int): Int =
        (data[key] as? Int) ?: defaultValue

    override fun getFloat(key: String, defaultValue: Float): Float =
        (data[key] as? Float) ?: defaultValue

    @Suppress("UNCHECKED_CAST")
    override fun getStringSet(key: String): Set<String> =
        (data[key] as? Set<String>)?.toSet() ?: emptySet()

    override fun contains(key: String): Boolean = data.containsKey(key)

    override fun putString(key: String, value: String?) {
        if (value == null) data.remove(key) else data[key] = value
    }

    override fun putBoolean(key: String, value: Boolean) {
        data[key] = value
    }

    override fun putInt(key: String, value: Int) {
        data[key] = value
    }

    override fun putFloat(key: String, value: Float) {
        data[key] = value
    }

    override fun putStringSet(key: String, values: Set<String>) {
        data[key] = values.toSet()
    }

    override fun remove(key: String) {
        data.remove(key)
    }
}

class SecureTokenStorageTest {

    @Test
    fun aesGcmEncryptsWithDistinctIvsAndDetectsTampering() {
        val cipher = AesGcmSecretCipher.inMemoryForTests()
        val secret = "zspeak-secret-bearer-token-192bits"

        val enc1 = cipher.encrypt(secret)
        val enc2 = cipher.encrypt(secret)

        assertTrue(enc1.startsWith(AesGcmSecretCipher.PREFIX))
        assertTrue(enc2.startsWith(AesGcmSecretCipher.PREFIX))
        assertNotEquals("Cada cifragem deve gerar IV aleatório distinto", enc1, enc2)
        assertFalse(enc1.contains(secret))
        assertEquals(secret, cipher.decrypt(enc1))
        assertEquals(secret, cipher.decrypt(enc2))

        // Adultera 1 byte do ciphertext — GCM deve rejeitar pela tag de autenticação.
        val rawBytes = Base64.getDecoder().decode(enc1.removePrefix(AesGcmSecretCipher.PREFIX))
        rawBytes[rawBytes.size - 1] = (rawBytes[rawBytes.size - 1].toInt() xor 0xFF).toByte()
        val tampered = AesGcmSecretCipher.PREFIX + Base64.getEncoder().encodeToString(rawBytes)
        assertNull(cipher.decrypt(tampered))
    }

    @Test
    fun pairingStoreEncryptsTokenAndMigratesLegacyPlaintextTransparently() {
        val kv = InMemoryKeyValueStore()
        val cipher = AesGcmSecretCipher.inMemoryForTests()

        // Simula instalação antiga com token em texto puro nas SharedPreferences.
        kv.putString("base_url", "https://zspeak.barberon.zandonais.com:8444")
        kv.putString(PairingStore.KEY_TOKEN_LEGACY, "legacy-plain-token-123")

        val store = PairingStore(kv = kv, cipher = cipher)

        // Deve ter migrado automaticamente no init e apagado o plaintext legado.
        assertFalse("Chave plaintext legada deve ser removida na migração", kv.contains(PairingStore.KEY_TOKEN_LEGACY))
        val storedCipher = kv.getString(PairingStore.KEY_TOKEN_ENCRYPTED, null)
        assertNotNull(storedCipher)
        assertTrue(storedCipher!!.startsWith(AesGcmSecretCipher.PREFIX))
        assertFalse(storedCipher.contains("legacy-plain-token-123"))

        val loaded = store.load()
        assertEquals("https://zspeak.barberon.zandonais.com:8444", loaded?.normalizedBaseUrl)
        assertEquals("legacy-plain-token-123", loaded?.cleanToken)

        // Novo save continua gravando somente cifrado.
        store.save(PairingConfig("https://novo.example.com", "novo-token-456"))
        assertFalse(kv.contains(PairingStore.KEY_TOKEN_LEGACY))
        assertFalse(kv.getString(PairingStore.KEY_TOKEN_ENCRYPTED, "")!!.contains("novo-token-456"))
        assertEquals("novo-token-456", store.load()?.cleanToken)

        store.clear()
        assertNull(store.load())
        assertFalse(kv.contains(PairingStore.KEY_TOKEN_ENCRYPTED))
    }

    @Test
    fun cloudAuthStoreEncryptsTokenAndMigratesLegacyPlaintext() {
        val kv = InMemoryKeyValueStore()
        val cipher = AesGcmSecretCipher.inMemoryForTests()

        kv.putString(CloudAuthStore.KEY_TOKEN_LEGACY, "cloud-legacy-secret")
        val authStore = CloudAuthStore(kv = kv, cipher = cipher)

        assertFalse(kv.contains(CloudAuthStore.KEY_TOKEN_LEGACY))
        assertEquals("cloud-legacy-secret", authStore.token)
        assertFalse(kv.getString(CloudAuthStore.KEY_TOKEN_ENCRYPTED, "")!!.contains("cloud-legacy-secret"))

        val user = CloudUserProfile(
            id = "00000000-0000-4000-8000-000000000001",
            email = "michel@example.com",
            name = "Michel",
        )
        authStore.saveAuthSession("fresh-cloud-token", user)
        assertEquals("fresh-cloud-token", authStore.token)
        assertTrue(authStore.isAuthenticated)
        assertFalse(kv.data.values.any { it.toString().contains("fresh-cloud-token") })
    }
}
