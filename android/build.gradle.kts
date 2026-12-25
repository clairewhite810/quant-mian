allprojects {
    repositories {
        google()
        mavenCentral()
        maven { url = uri("https://storage.googleapis.com/download.flutter.io") }
    }
}

val newBuildDir: Directory = rootProject.layout.buildDirectory.dir("../../build").get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}

// 核心修复：彻底删除 subprojects { evaluationDependsOn(":app") }，杜绝 generateLockfiles 重复注册崩溃

tasks.register("clean", Delete::class) {
    delete(rootProject.layout.buildDirectory)
}
