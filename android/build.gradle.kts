allprojects {
    repositories {
        // Optionally use locally pre-seeded artifacts (set CUPO_LOCAL_MAVEN or
        // keep ~/.gradle/cupo-local-maven / ~/.gradle/cupo-flutter-maven) so an
        // offline/slow-network build does not block on remote downloads.
        listOf(
            System.getenv("CUPO_LOCAL_MAVEN"),
            System.getProperty("user.home") + "/.gradle/cupo-local-maven",
            System.getProperty("user.home") + "/.gradle/cupo-flutter-maven",
        ).filterNotNull()
            .map { java.io.File(it) }
            .filter { it.isDirectory }
            .forEach { dir -> maven { url = dir.toURI() } }
        // Domestic mirrors: this project is developed in mainland China
        // and direct access to repo1.maven.org is frequently slow/blocked.
        maven { url = uri("https://maven.aliyun.com/repository/public") }
        maven { url = uri("https://maven.aliyun.com/repository/google") }
        maven { url = uri("https://maven.aliyun.com/repository/gradle-plugin") }
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}

// Several Flutter plugin packages compile Java sources that import
// androidx.annotation without declaring the dependency. Inject it into every
// Android subproject so plugin modules resolve it during their own compile.
subprojects {
    plugins.withId("com.android.library") {
        dependencies.add("implementation", "androidx.annotation:annotation:1.9.1")
    }
    plugins.withId("com.android.application") {
        dependencies.add("implementation", "androidx.annotation:annotation:1.9.1")
    }
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
