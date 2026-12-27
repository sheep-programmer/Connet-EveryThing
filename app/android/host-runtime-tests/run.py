"""Compile the real HostRuntime.kt state policy and run it on the host JVM.

Uses cached Gradle Kotlin artifacts and an installed Android SDK jar; no
Gradle dependency changes, Android runtime, emulator or device are needed.
"""
import os
from pathlib import Path
import re
import subprocess
import tempfile

here = Path(__file__).resolve().parent
cache = Path.home() / ".gradle/caches/modules-2/files-2.1"


def artifact(group, name, version=None):
    choices = list((cache / group / name).glob(f"{version or '*' }/*/{name}-*.jar"))
    if not choices:
        raise SystemExit(f"Missing cached Kotlin test dependency: {group}:{name}")
    return max(choices, key=lambda p: tuple(map(int, re.findall(r"\d+", p.parents[1].name))))


compiler = artifact("org.jetbrains.kotlin", "kotlin-compiler-embeddable")
version = compiler.parents[1].name
stdlib = artifact("org.jetbrains.kotlin", "kotlin-stdlib", version)
junit = artifact("junit", "junit", "4.13.2")
hamcrest = artifact("org.hamcrest", "hamcrest-core", "1.3")
compiler_deps = [
    compiler, stdlib,
    artifact("org.jetbrains.kotlin", "kotlin-script-runtime", version),
    artifact("org.jetbrains.kotlin", "kotlin-daemon-embeddable", version),
    artifact("org.jetbrains.kotlin", "kotlin-reflect"),
    artifact("org.jetbrains.intellij.deps", "trove4j"),
    artifact("org.jetbrains.kotlinx", "kotlinx-coroutines-core-jvm"),
    artifact("org.jetbrains", "annotations"),
]
sdk = Path(os.environ.get("ANDROID_HOME", str(Path.home() / "Library/Android/sdk")))
android = max((sdk / "platforms").glob("*/android.jar"), key=lambda p: tuple(map(int, re.findall(r"\d+", p.parent.name))))
java_home = Path(os.environ.get("JAVA_HOME", "/Applications/Android Studio.app/Contents/jbr/Contents/Home"))
java = str(java_home / "bin/java")
source = here.parent / "app/src/main/kotlin/dev/cet/cet_app/HostRuntime.kt"
tests = here.parent / "app/src/test/kotlin/dev/cet/cet_app/HostRuntimeStateTest.kt"
with tempfile.TemporaryDirectory(prefix="cet-host-policy-") as temporary:
    output = str(Path(temporary) / "tests.jar")
    subprocess.run([
        java, "-cp", os.pathsep.join(map(str, compiler_deps)),
        "org.jetbrains.kotlin.cli.jvm.K2JVMCompiler",
        "-no-stdlib", "-no-reflect", "-jvm-target", "17",
        "-classpath", os.pathsep.join(map(str, [stdlib, android, junit, hamcrest])),
        "-d", output, str(source), str(here / "HostNativeStubs.kt"), str(tests),
    ], check=True)
    raise SystemExit(subprocess.run([
        java, "-cp", os.pathsep.join(map(str, [output, stdlib, android, junit, hamcrest])),
        "org.junit.runner.JUnitCore", "dev.cet.cet_app.HostRuntimeStateTest",
    ]).returncode)
