package com.zspeak.android

import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.nio.charset.StandardCharsets
import java.security.KeyStore
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Contrato de criptografia autenticada para tokens persistidos localmente no dispositivo. */
interface SecretCipher {
    fun encrypt(plaintext: String): String
    fun decrypt(ciphertext: String): String?
}

/** Abstração mínima de chave-valor para permitir testes unitários JVM sem Robolectric. */
interface KeyValueStore {
    fun getString(key: String, defaultValue: String? = null): String?
    fun getBoolean(key: String, defaultValue: Boolean = false): Boolean
    fun getInt(key: String, defaultValue: Int = 0): Int
    fun getFloat(key: String, defaultValue: Float = 0f): Float
    fun getStringSet(key: String): Set<String>
    fun contains(key: String): Boolean
    fun putString(key: String, value: String?)
    fun putBoolean(key: String, value: Boolean)
    fun putInt(key: String, value: Int)
    fun putFloat(key: String, value: Float)
    fun putStringSet(key: String, values: Set<String>)
    fun remove(key: String)
}

/** Implementação de [KeyValueStore] respaldada por [SharedPreferences] privado do app. */
class SharedPreferencesKeyValueStore(
    private val prefs: SharedPreferences,
) : KeyValueStore {
    override fun getString(key: String, defaultValue: String?): String? =
        prefs.getString(key, defaultValue)

    override fun getBoolean(key: String, defaultValue: Boolean): Boolean =
        prefs.getBoolean(key, defaultValue)

    override fun getInt(key: String, defaultValue: Int): Int =
        prefs.getInt(key, defaultValue)

    override fun getFloat(key: String, defaultValue: Float): Float =
        prefs.getFloat(key, defaultValue)

    override fun getStringSet(key: String): Set<String> =
        prefs.getStringSet(key, emptySet())?.toSet() ?: emptySet()

    override fun contains(key: String): Boolean = prefs.contains(key)

    override fun putString(key: String, value: String?) {
        if (value == null) {
            prefs.edit().remove(key).apply()
        } else {
            prefs.edit().putString(key, value).apply()
        }
    }

    override fun putBoolean(key: String, value: Boolean) {
        prefs.edit().putBoolean(key, value).apply()
    }

    override fun putInt(key: String, value: Int) {
        prefs.edit().putInt(key, value).apply()
    }

    override fun putFloat(key: String, value: Float) {
        prefs.edit().putFloat(key, value).apply()
    }

    override fun putStringSet(key: String, values: Set<String>) {
        prefs.edit().putStringSet(key, values.toSet()).apply()
    }

    override fun remove(key: String) {
        prefs.edit().remove(key).apply()
    }
}

/**
 * Cifra AES-256-GCM autenticada (tag de 128 bits, IV gerado aleatoriamente pelo provider).
 * Formato gravado: `enc:v1:<base64([ivLen][iv][ciphertext+tag])>`.
 */
class AesGcmSecretCipher(
    private val keyProvider: () -> SecretKey,
) : SecretCipher {

    override fun encrypt(plaintext: String): String {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        // Não fornece IV manualmente para respeitar `randomizedEncryptionRequired = true` do Android Keystore.
        cipher.init(Cipher.ENCRYPT_MODE, keyProvider())
        val iv = cipher.iv
        require(iv != null && iv.isNotEmpty() && iv.size <= 32) {
            "IV AES-GCM inválido gerado pelo provedor criptográfico."
        }
        val encrypted = cipher.doFinal(plaintext.toByteArray(StandardCharsets.UTF_8))
        val payload = ByteArray(1 + iv.size + encrypted.size)
        payload[0] = iv.size.toByte()
        System.arraycopy(iv, 0, payload, 1, iv.size)
        System.arraycopy(encrypted, 0, payload, 1 + iv.size, encrypted.size)
        return PREFIX + Base64.getEncoder().encodeToString(payload)
    }

    override fun decrypt(ciphertext: String): String? {
        if (!ciphertext.startsWith(PREFIX)) return null
        val encoded = ciphertext.removePrefix(PREFIX)
        return runCatching {
            val payload = Base64.getDecoder().decode(encoded)
            if (payload.size < 2) return null
            val ivLen = payload[0].toInt() and 0xFF
            if (ivLen < 12 || ivLen > 32 || payload.size <= 1 + ivLen) return null
            val iv = payload.copyOfRange(1, 1 + ivLen)
            val encrypted = payload.copyOfRange(1 + ivLen, payload.size)
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, keyProvider(), GCMParameterSpec(GCM_TAG_BITS, iv))
            val plainBytes = cipher.doFinal(encrypted)
            String(plainBytes, StandardCharsets.UTF_8)
        }.getOrNull()
    }

    companion object {
        const val PREFIX = "enc:v1:"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val GCM_TAG_BITS = 128

        /** Cria uma cifra AES-256-GCM em memória (ideal para testes JUnit na JVM). */
        fun inMemoryForTests(): AesGcmSecretCipher {
            val generator = KeyGenerator.getInstance("AES")
            generator.init(256)
            val key = generator.generateKey()
            return AesGcmSecretCipher { key }
        }
    }
}

/**
 * Armazenamento de chave simétrica AES-256-GCM no Android Keystore (hardware-backed quando disponível).
 */
class AndroidKeystoreCipher(
    private val alias: String = DEFAULT_KEY_ALIAS,
) : SecretCipher {

    private val delegate = AesGcmSecretCipher { getOrCreateSecretKey() }

    override fun encrypt(plaintext: String): String = delegate.encrypt(plaintext)

    override fun decrypt(ciphertext: String): String? = delegate.decrypt(ciphertext)

    @Synchronized
    private fun getOrCreateSecretKey(): SecretKey {
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        val existing = keyStore.getEntry(alias, null) as? KeyStore.SecretKeyEntry
        if (existing != null) {
            return existing.secretKey
        }
        val keyGenerator = KeyGenerator.getInstance(
            KeyProperties.KEY_ALGORITHM_AES,
            ANDROID_KEYSTORE,
        )
        val spec = KeyGenParameterSpec.Builder(
            alias,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            .build()
        keyGenerator.init(spec)
        return keyGenerator.generateKey()
    }

    companion object {
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        const val DEFAULT_KEY_ALIAS = "zspeak_secrets_aes256_gcm_v1"
    }
}

/**
 * Caixa de segredo com migração transparente de chaves legadas em texto puro para armazenamento criptografado.
 */
class EncryptedPreferenceSecret(
    private val store: KeyValueStore,
    private val cipher: SecretCipher,
    private val encryptedKey: String,
    private val legacyPlaintextKey: String,
) {
    /**
     * Lê o segredo descriptografado; se só existir no formato legado em texto puro,
     * migra automaticamente para `encryptedKey` e apaga a chave legada.
     */
    fun read(): String? {
        val encrypted = store.getString(encryptedKey, null)
        if (!encrypted.isNullOrBlank()) {
            val decrypted = cipher.decrypt(encrypted)
            if (!decrypted.isNullOrBlank()) {
                // Garante remoção de eventual resquício legado.
                if (store.contains(legacyPlaintextKey)) {
                    store.remove(legacyPlaintextKey)
                }
                return decrypted
            }
        }

        val legacy = store.getString(legacyPlaintextKey, null)?.trim()
        if (!legacy.isNullOrEmpty()) {
            val migrated = runCatching { cipher.encrypt(legacy) }.getOrNull()
            if (!migrated.isNullOrBlank()) {
                store.putString(encryptedKey, migrated)
                store.remove(legacyPlaintextKey)
            }
            return legacy
        }
        return null
    }

    /** Grava o segredo cifrado e remove qualquer chave legada em texto puro. */
    fun save(secret: String) {
        val cleaned = secret.trim()
        if (cleaned.isEmpty()) {
            clear()
            return
        }
        val encrypted = cipher.encrypt(cleaned)
        store.putString(encryptedKey, encrypted)
        store.remove(legacyPlaintextKey)
    }

    /** Remove tanto a versão cifrada quanto eventual legado em texto puro. */
    fun clear() {
        store.remove(encryptedKey)
        store.remove(legacyPlaintextKey)
    }
}
