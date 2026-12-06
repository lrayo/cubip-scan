import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

data class ReleaseSigning(
    val storeFile: File,
    val storePassword: String,
    val keyAlias: String,
    val keyPassword: String,
)

fun pickSigningValue(envName: String, props: Properties, propName: String): String? {
    val fromEnv = System.getenv(envName)?.trim()?.takeIf { it.isNotEmpty() }
    if (fromEnv != null) return fromEnv
    return props.getProperty(propName)?.trim()?.takeIf { it.isNotEmpty() }
}

fun loadReleaseSigning(): ReleaseSigning? {
    val props = Properties()
    val propsFile = rootProject.file("key.properties")
    if (propsFile.isFile) {
        FileInputStream(propsFile).use { props.load(it) }
    }
    val storePath = pickSigningValue("CUBIP_UPLOAD_STORE_FILE", props, "storeFile")
    val storePassword = pickSigningValue("CUBIP_UPLOAD_STORE_PASSWORD", props, "storePassword")
    val keyAlias = pickSigningValue("CUBIP_UPLOAD_KEY_ALIAS", props, "keyAlias")
    val keyPassword = pickSigningValue("CUBIP_UPLOAD_KEY_PASSWORD", props, "keyPassword")
    if (storePath == null && storePassword == null && keyAlias == null && keyPassword == null) {
        return null
    }
    if (storePath == null || storePassword == null || keyAlias == null || keyPassword == null) {
        throw GradleException(
            "La firma de release está incompleta. Hacen falta storeFile, storePassword, keyAlias y keyPassword en android/key.properties o en las variables CUBIP_UPLOAD_*. No se usa la clave de depuración.",
        )
    }
    val candidate = File(storePath)
    val storeFile = if (candidate.isAbsolute) candidate else rootProject.file(storePath)
    if (!storeFile.isFile) {
        throw GradleException(
            "No se encuentra el keystore de release. No se usa la clave de depuración.",
        )
    }
    return ReleaseSigning(storeFile, storePassword, keyAlias, keyPassword)
}

val releaseSigning = loadReleaseSigning()

android {
    namespace = "com.megadeep.cubip_scan"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = (project.findProperty("CUBIP_APPLICATION_ID") as String?) ?: "com.megadeep.cubipscan"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion.coerceAtLeast(24)
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // No depende de applicationId. Con
        // -PCUBIP_APPLICATION_ID=com.megadeep.cubipscan.staging el esquema
        // sigue siendo com.megadeep.cubipscan y la redirect sigue siendo
        // com.megadeep.cubipscan:/oauth. No hace falta registrar otra.
        manifestPlaceholders["appAuthRedirectScheme"] = "com.megadeep.cubipscan"
    }

    // Misma applicationId en demo y cliente (sin sufijo .demo) para conservar
    // el redirect de OIDC com.megadeep.cubipscan. No se pueden instalar las
    // dos a la vez en el mismo aparato.
    flavorDimensions += "env"
    productFlavors {
        create("demo") {
            dimension = "env"
        }
        create("cliente") {
            dimension = "env"
        }
    }

    val signing = releaseSigning
    signingConfigs {
        if (signing != null) {
            create("release") {
                storeFile = signing.storeFile
                storePassword = signing.storePassword
                keyAlias = signing.keyAlias
                keyPassword = signing.keyPassword
            }
        }
    }

    buildTypes {
        release {
            if (signing != null) {
                signingConfig = signingConfigs.getByName("release")
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
        // Flutter crea profile como copia de debug. Sin esto, el APK de profile
        // se firma con la clave de depuración.
        getByName("profile") {
            if (signing != null) {
                signingConfig = signingConfigs.getByName("release")
            } else {
                signingConfig = null
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

gradle.taskGraph.whenReady {
    val wantsDistributable = allTasks.any { task ->
        val name = task.name
        name.contains("Release") || name.contains("Profile")
    }
    if (wantsDistributable && releaseSigning == null) {
        throw GradleException(
            "La build de release o profile exige un keystore externo (android/key.properties o las variables CUBIP_UPLOAD_STORE_FILE, CUBIP_UPLOAD_STORE_PASSWORD, CUBIP_UPLOAD_KEY_ALIAS y CUBIP_UPLOAD_KEY_PASSWORD). No se firma con la clave de depuración.",
        )
    }
}
