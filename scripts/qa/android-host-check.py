"""Run the Android host integration test without installing over the normal app."""
import argparse
import secrets
import shutil
import subprocess
import tempfile
from pathlib import Path

APP = Path(__file__).resolve().parents[2] / 'app'
NORMAL_ID = 'dev.cet.cet_app'


def stage(folder, package):
    for name in ('pubspec.yaml', 'pubspec.lock'):
        shutil.copy2(APP / name, folder / name)
    for name in ('android', 'assets', 'lib', 'integration_test'):
        shutil.copytree(APP / name, folder / name,
                        ignore=shutil.ignore_patterns('.gradle', 'build', '.cxx', '.kotlin'))
    gradle = folder / 'android/app/build.gradle.kts'
    contents = gradle.read_text()
    original = f'applicationId = "{NORMAL_ID}"'
    if contents.count(original) != 1:
        raise RuntimeError('无法定位测试包名，未执行安装')
    gradle.write_text(contents.replace(original, f'applicationId = "{package}"'))
    # Use the platform's filesDir in every user profile.
    subprocess.run(['flutter', 'pub', 'get', '--offline'], cwd=folder, check=True)


def run(serial):
    package = NORMAL_ID + '.hostcheck' + secrets.token_hex(6)
    adb = ['adb', '-s', serial]

    def installed(name):
        result = subprocess.run([*adb, 'shell', 'pm', 'list', 'packages', name],
                                check=True, capture_output=True, text=True, timeout=15)
        return f'package:{name}' in result.stdout.splitlines()

    if installed(package):
        raise RuntimeError('测试包名已存在')
    original_present = installed(NORMAL_ID)
    abi = subprocess.check_output(
        [*adb, 'shell', 'getprop', 'ro.product.cpu.abi'], text=True).strip()
    target = {'arm64-v8a': 'android-arm64', 'armeabi-v7a': 'android-arm',
              'x86_64': 'android-x64'}[abi]
    sdk = int(subprocess.check_output(
        [*adb, 'shell', 'getprop', 'ro.build.version.sdk'], text=True))

    with tempfile.TemporaryDirectory(prefix='cet-android-') as temp:
        folder = Path(temp)
        stage(folder, package)
        try:
            # A permission change during engine startup can recreate the
            # activity and leave the integration runner on the old isolate.
            if sdk >= 33:
                subprocess.run([
                    'flutter', 'build', 'apk', '--debug', '--no-pub',
                    f'--target-platform={target}', '--dart-define=CET_CORE=local'
                ], cwd=folder, check=True, timeout=900)
                apk = folder / 'build/app/outputs/flutter-apk/app-debug.apk'
                # No replacement flag. The bootstrap must never replace an existing app.
                subprocess.run([*adb, 'install', '-t', apk], check=True, timeout=180)
                subprocess.run([*adb, 'shell', 'pm', 'grant', package,
                                'android.permission.POST_NOTIFICATIONS'], check=True, timeout=20)
            result = subprocess.run([
                'flutter', 'test', '--no-pub', '--no-uninstall', '-r', 'expanded',
                'integration_test/android_host_test.dart', '-d', serial,
                '--dart-define=CET_CORE=local'
            ], cwd=folder, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                timeout=900)
            print(result.stdout, flush=True)
            result.check_returncode()
            if 'All tests passed!' not in result.stdout:
                raise RuntimeError('测试进程已退出，但未完成全部断言')
        finally:
            if installed(package):
                subprocess.run([*adb, 'uninstall', package], check=True, timeout=60)
            if original_present and not installed(NORMAL_ID):
                raise RuntimeError('原应用安装状态已变化，请检查测试设备')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('serial')
    run(parser.parse_args().serial)
