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

// 注：file_picker 等が compileSdk 34 を宣言するため、SDK 側に
// platforms;android-34 を追加済み（2026-12-02、dl.google.com から直接配置）。

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
