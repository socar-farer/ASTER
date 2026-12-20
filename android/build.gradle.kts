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

    // Several published Flutter plugins still declare an old compileSdk (e.g. file_picker 8.x
    // compiles against android-34), which fails AGP's AAR metadata check as soon as a
    // transitive dependency requires API 36. Raising compileSdk for those plugin modules is
    // the supported way to keep them building without forking the packages.
    // This hook has to be registered before evaluationDependsOn(":app") below.
    afterEvaluate {
        val androidExt = extensions.findByName("android") ?: return@afterEvaluate
        try {
            val setter = androidExt.javaClass.getMethod("compileSdkVersion", Integer.TYPE)
            setter.invoke(androidExt, 36)
        } catch (_: Throwable) {
            // Older/newer AGP shapes: leave the module's own compileSdk untouched.
        }
    }
}

subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
