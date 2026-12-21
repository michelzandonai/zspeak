import org.gradle.api.GradleException

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

val releaseKeystorePath = System.getenv("ZSPEAK_ANDROID_KEYSTORE_PATH")?.trim().orEmpty()
val releaseKeystorePassword = System.getenv("ZSPEAK_ANDROID_KEYSTORE_PASSWORD").orEmpty()
val releaseKeyAlias = System.getenv("ZSPEAK_ANDROID_KEY_ALIAS")?.trim().orEmpty()
val releaseKeyPassword = System.getenv("ZSPEAK_ANDROID_KEY_PASSWORD").orEmpty()

val hasCompleteReleaseSigningConfig = releaseKeystorePath.isNotEmpty() &&
    releaseKeystorePassword.isNotEmpty() &&
    releaseKeyAlias.isNotEmpty() &&
    releaseKeyPassword.isNotEmpty()

android {
    namespace = "com.zspeak.android"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.zspeak.android"
        minSdk = 26
        // Mantido em 34 ate validacao em device fisico devido ao edge-to-edge obrigatorio em API 35+.
        targetSdk = 34
        versionCode = 210
        versionName = "1.0.110"
    }

    signingConfigs {
        create("release") {
            if (hasCompleteReleaseSigningConfig) {
                storeFile = file(releaseKeystorePath)
                storePassword = releaseKeystorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            if (hasCompleteReleaseSigningConfig) {
                signingConfig = signingConfigs.getByName("release")
            }
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }
}

// Garante erro explícito ao solicitar build release sem credenciais de assinatura configuradas.
gradle.taskGraph.whenReady {
    val wantsReleaseBuild = allTasks.any { task ->
        val name = task.name.lowercase()
        name.contains("assemblerelease") ||
            name.contains("bundlerelease") ||
            name.contains("packagerelease")
    }
    if (wantsReleaseBuild) {
        val missing = mutableListOf<String>()
        if (releaseKeystorePath.isEmpty()) missing.add("ZSPEAK_ANDROID_KEYSTORE_PATH")
        if (releaseKeystorePassword.isEmpty()) missing.add("ZSPEAK_ANDROID_KEYSTORE_PASSWORD")
        if (releaseKeyAlias.isEmpty()) missing.add("ZSPEAK_ANDROID_KEY_ALIAS")
        if (releaseKeyPassword.isEmpty()) missing.add("ZSPEAK_ANDROID_KEY_PASSWORD")
        if (missing.isNotEmpty()) {
            throw GradleException(
                "Build release exige variáveis de assinatura configuradas: ${missing.joinToString(", ")}.",
            )
        }
        val keystoreFile = file(releaseKeystorePath)
        if (!keystoreFile.isFile) {
            throw GradleException(
                "Keystore de assinatura release não encontrado em ZSPEAK_ANDROID_KEYSTORE_PATH=$releaseKeystorePath.",
            )
        }
    }
}

dependencies {
    implementation("androidx.core:core-ktx:1.13.1")
    implementation("androidx.appcompat:appcompat:1.7.0")
    implementation("com.google.android.material:material:1.12.0")

    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20240303")
}
