pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        // Optionally use locally pre-seeded artifacts (see android/build.gradle.kts).
        listOf(
            System.getenv("CUPO_LOCAL_MAVEN"),
            System.getProperty("user.home") + "/.gradle/cupo-local-maven",
            System.getProperty("user.home") + "/.gradle/cupo-flutter-maven",
        ).filterNotNull()
            .map { java.io.File(it) }
            .filter { it.isDirectory }
            .forEach { dir -> maven { url = dir.toURI() } }
        // Domestic mirrors first: AGP / Kotlin plugin downloads otherwise stall
        // behind the machine-wide proxy in mainland China.
        maven { url = uri("https://maven.aliyun.com/repository/gradle-plugin") }
        maven { url = uri("https://maven.aliyun.com/repository/google") }
        maven { url = uri("https://maven.aliyun.com/repository/public") }
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "9.3.1" apply false
    id("org.jetbrains.kotlin.android") version "2.4.20" apply false
}

include(":app")
