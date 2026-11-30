allprojects {
    repositories {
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
subprojects {
    project.evaluationDependsOn(":app")
}
// Phase 8 (CI run #4): file_picker is compiled against android-34
// while its flutter_plugin_android_lifecycle dependency requires
// compileSdk 36 or later, so :file_picker:checkDebugAarMetadata
// fails the whole build. Raise every library project that sits below
// the app's compileSdk (36) up to 36. Compile-time only: targetSdk,
// minSdk and runtime behavior are untouched. (Jaani v1.4.0 / Magic
// Box v1.0.16 pattern — registered from beforeProject, not a
// subprojects afterEvaluate: Flutter evaluates plugin projects
// early, and calling afterEvaluate on an already evaluated project
// is an error — beforeProject always runs first, so the callback is
// in place before any project finishes evaluating and before AGP
// reads the value.)
gradle.beforeProject {
    afterEvaluate {
        val libraryExtension =
            extensions.findByType(com.android.build.gradle.LibraryExtension::class.java)
        if (libraryExtension != null && (libraryExtension.compileSdk ?: 0) < 36) {
            libraryExtension.compileSdk = 36
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
