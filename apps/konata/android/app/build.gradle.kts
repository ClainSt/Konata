import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.util.Base64

plugins {
    id("com.android.application")
    // Flutter Gradle 插件必须在 Android 与 Kotlin Gradle 插件之后应用。
    id("dev.flutter.flutter-gradle-plugin")
}

/// 解析 Flutter 传入的 Base64 编码 `dart-defines`，提取并校验 `KONATA_LANE` 车道标识。
/// 默认空值或 `main` 返回空字符串以保持正式包名不变；其他合法标识返回小写车道名。
fun resolveKonataLane(): String {
    val rawDefines = project.findProperty("dart-defines")?.toString().orEmpty()
    if (rawDefines.isBlank()) return ""
    val decoder = Base64.getDecoder()
    var resolved = ""
    for (encodedItem in rawDefines.split(',')) {
        val trimmed = encodedItem.trim()
        if (trimmed.isEmpty()) continue
        val decoded = try {
            String(decoder.decode(trimmed), StandardCharsets.UTF_8)
        } catch (_: IllegalArgumentException) {
            continue
        }
        if (decoded.startsWith("KONATA_LANE=")) {
            resolved = decoded.substringAfter("KONATA_LANE=").trim().lowercase()
        }
    }
    if (resolved.isEmpty() || resolved == "main") return ""
    require(Regex("^[a-z][a-z0-9_]{0,31}$").matches(resolved)) {
        "KONATA_LANE 仅允许小写字母开头的字母、数字与下划线（长度不超过 32 位）：$resolved"
    }
    return resolved
}

val konataLane = resolveKonataLane()
val laneIdSuffix = if (konataLane.isEmpty()) "" else ".$konataLane"
val isolatedSafInstrumentation = System.getenv("KONATA_SAF_INSTRUMENTATION") == "1"
if (isolatedSafInstrumentation) {
    require(konataLane in setOf("android_saf_audit", "android_detail_audit", "android_settings_audit", "android_scan_audit", "android_history_audit", "android_library_audit") && System.getenv("KONATA_ISOLATED_VALIDATION") == "1") {
        "原生验收只能构建明确授权的独立调试包"
    }
}
val publicKeystore = File(System.getProperty("user.home"), ".konata/konata-release.p12")
val publicKeyAlias = "konata"
val publicKeyPassword = providers.environmentVariable("KONATA_SIGNING_PASSWORD")
val scraperPackage = providers.environmentVariable("KONATA_SCRAPER_PACKAGE").orNull == "1"
val isolatedReleaseValidation = scraperPackage ||
    providers.environmentVariable("KONATA_RELEASE_VALIDATION").orNull == "1"
val defaultAppLabel = when {
    scraperPackage && konataLane.isNotEmpty() -> "Konata Scraper Test (${konataLane.uppercase()})"
    scraperPackage -> "Konata Scraper Test"
    konataLane.isNotEmpty() -> "Konata (${konataLane.uppercase()})"
    else -> "Konata"
}
val debugAppLabel = if (konataLane.isNotEmpty()) {
    "Konata (${konataLane.uppercase()})"
} else {
    "Konata 测试"
}

android {
    namespace = "com.anime.konata"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    buildFeatures {
        resValues = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.anime.konata"
        if (isolatedSafInstrumentation) {
            testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        }
        resValue("string", "konata_app_name", defaultAppLabel)
        manifestPlaceholders["konataLabel"] = "@string/konata_app_name"
        // 以下最小/目标 SDK 与版本号配置按 Flutter 宿主配置自动注入。
        // 相关构建参数遵循 Flutter Gradle 插件规范。
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("publicRelease") {
            storeFile = publicKeystore
            storePassword = publicKeyPassword.orNull
            keyAlias = publicKeyAlias
            keyPassword = publicKeyPassword.orNull
        }
    }
    buildTypes {
        debug {
            val debugBaseSuffix =
                if (System.getenv("KONATA_ISOLATED_VALIDATION") == "1") ".validation" else ".debug"
            applicationIdSuffix = "$laneIdSuffix$debugBaseSuffix"
            resValue("string", "konata_app_name", debugAppLabel)
        }
        getByName("profile") {
            applicationIdSuffix = "$laneIdSuffix.profile"
        }
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            if (isolatedReleaseValidation) {
                val validationSuffix = if (scraperPackage) ".scrapervalidation" else ".acceptance"
                applicationIdSuffix = "$laneIdSuffix$validationSuffix"
                signingConfig = signingConfigs.getByName("debug")
            } else {
                if (laneIdSuffix.isNotEmpty()) {
                    applicationIdSuffix = laneIdSuffix
                }
                signingConfig = signingConfigs.getByName("publicRelease")
            }
        }
    }
}

if (isolatedSafInstrumentation) {
    dependencies {
        androidTestImplementation("androidx.test:runner:1.3.0")
        androidTestImplementation("androidx.test:rules:1.2.0")
        androidTestImplementation("junit:junit:4.12")
    }
}

// 许可随每个构建变体自动打包，输入取自当前源码而非本机缓存。
abstract class PrepareKonataLicenseAssets : DefaultTask() {
    @get:InputFiles
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val licenseFiles: ConfigurableFileCollection

    @get:InputFiles
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val datasetNotices: ConfigurableFileCollection

    @get:InputDirectory
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val nativeNotices: DirectoryProperty

    @get:OutputDirectory
    abstract val outputDirectory: DirectoryProperty

    @get:javax.inject.Inject
    abstract val fileSystemOperations: org.gradle.api.file.FileSystemOperations

    @TaskAction
    fun prepare() {
        // 缺失任何约定输入必须失败，不能生成残缺许可包。
        (licenseFiles.files + datasetNotices.files).forEach {
            check(it.isFile) { "缺少许可材料：$it" }
        }
        val notices = nativeNotices.get().asFile
        val index = notices.resolve("SHA256SUMS")
        check(index.isFile && notices.resolve("PROVENANCE.json").isFile) { "缺少原生许可索引" }
        val entries = index.readLines().filter { it.isNotBlank() }.map { line ->
            val parts = line.split("  ", limit = 2)
            check(parts.size == 2 && parts[0].matches(Regex("[0-9a-f]{64}"))) { "原生许可索引无效" }
            val relative = parts[1]
            check(relative.isNotBlank() && !relative.contains('\\') &&
                relative.split('/').none { it.isEmpty() || it == "." || it == ".." }) { "原生许可路径无效" }
            val file = notices.resolve(relative)
            check(file.isFile && file.canonicalFile.toPath().startsWith(notices.canonicalFile.toPath())) {
                "缺少或越界的原生许可：$relative"
            }
            val digest = MessageDigest.getInstance("SHA-256").digest(file.readBytes())
                .joinToString("") { "%02x".format(it) }
            check(digest == parts[0]) { "原生许可校验失败：$relative" }
            relative
        }
        check(entries.isNotEmpty() && entries.toSet().size == entries.size) { "原生许可索引为空或重复" }
        val actual = notices.walkTopDown().filter { it.isFile }
            .map { it.relativeTo(notices).invariantSeparatorsPath }.toSet()
        check(actual == entries.toSet() + setOf("SHA256SUMS", "PROVENANCE.json")) { "原生许可文件与索引不符" }
        fileSystemOperations.sync {
            into(outputDirectory)
            from(licenseFiles) { into("licenses") }
            from(datasetNotices) { into("licenses/datasets") }
            from(nativeNotices) { into("licenses/native/android") }
        }
    }
}

val konataLicenseRepo = rootProject.projectDir.resolve("../../..").canonicalFile
val konataLicenseFiles = listOf(
    "LICENSE",
    "THIRD_PARTY_NOTICES",
    "native/licenses/LGPL-2.1.txt",
    "native/licenses/LGPL-3.0.txt",
    "native/konata-native/android-manifest.json",
)
val konataDatasetNotices = listOf(
    "filebot-data.txt",
    "open-ani-bangumi-tmdb-cc-by-4.0.txt",
    "wikidata-cc0.txt",
).map { "apps/konata/assets/licenses/$it" }
androidComponents.onVariants { variant ->
    val variantName = variant.name.replaceFirstChar { it.uppercaseChar() }
    val prepareLicenses = tasks.register<PrepareKonataLicenseAssets>("prepare${variantName}KonataLicenseAssets") {
        licenseFiles.from(konataLicenseFiles.map { konataLicenseRepo.resolve(it) })
        datasetNotices.from(konataDatasetNotices.map { konataLicenseRepo.resolve(it) })
        nativeNotices.set(konataLicenseRepo.resolve("native/licenses/android"))
    }
    checkNotNull(variant.sources.assets).addGeneratedSourceDirectory(
        prepareLicenses,
        PrepareKonataLicenseAssets::outputDirectory,
    )
}

// 缺少正式签名凭据时必须直接阻断构建，避免 AGP 意外产出未签名 APK。
tasks.matching { it.name == "preReleaseBuild" }.configureEach {
    doFirst {
        check(isolatedReleaseValidation || (publicKeystore.isFile && !publicKeyPassword.orNull.isNullOrBlank())) {
            "正式签名构建需要本机发布密钥 ~/.konata/konata-release.p12 及 KONATA_SIGNING_PASSWORD。"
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
    target = "lib/main_android.dart"
}

// 对缺省 `lib/main.dart` 与主干实机基准自动映射至 Android 专用裁剪入口，
// 绝不覆写其他显式传入的专项集成测试入口（如 `integration_test/playback_...`）。
gradle.projectsEvaluated {
    tasks.withType<com.flutter.gradle.tasks.FlutterTask>().configureEach {
        val normalized = targetPath?.replace('\\', '/')?.trim()
        val isDefaultMain =
            normalized.isNullOrEmpty() ||
                normalized == "lib/main.dart" ||
                normalized.endsWith("/lib/main.dart")
        val isSharedWorkload =
            normalized == "integration_test/runtime_workload_test.dart" ||
                (normalized != null &&
                    normalized.endsWith("/integration_test/runtime_workload_test.dart"))
        if (isDefaultMain) {
            targetPath = "lib/main_android.dart"
        } else if (isSharedWorkload) {
            targetPath = "integration_test/runtime_workload_android_test.dart"
        }
    }
}
