"""Exercise packaging in a temporary repo with fake build/signing tools; no UI."""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "build-macos-app.sh"


class MacBundleTest(unittest.TestCase):
    def test_bundle_contains_an_executable_signed_cli(self):
        with tempfile.TemporaryDirectory(prefix="cet-macos-package-") as tmp:
            root = Path(tmp)
            (root / "scripts").mkdir()
            (root / "app").mkdir()
            shutil.copyfile(SCRIPT, root / "scripts/build-macos-app.sh")
            tools = root / "tools"
            tools.mkdir()
            driver = tools / "driver"
            driver.write_text("""#!/usr/bin/env python3
from pathlib import Path
import os,sys
name=Path(sys.argv[0]).name
args=sys.argv[1:]
with open(os.environ['CET_TEST_TOOL_LOG'],'a') as log: log.write(name+' '+' '.join(args)+'\\n')
root=Path(os.environ['CET_TEST_ROOT'])
if name=='cargo':
    profile='release' if '--release' in args else 'debug'
    out=root/'target'/profile
    out.mkdir(parents=True,exist_ok=True)
    package=args[args.index('-p')+1]
    target={'cet-ffi':'libcet_ffi.dylib','cet-sandbox':'cet-native-helper','cet':'cet'}[package]
    (out/target).write_text('#!/bin/sh\\necho cet\\n')
elif name=='flutter':
    product='Release' if '--release' in args else 'Debug'
    assets=root/'app/build/macos/Build/Products'/product/'cet_app.app/Contents/Frameworks/App.framework/Resources/flutter_assets'
    for name in ['fonts/MaterialIcons-Regular.otf','assets/fonts/JetBrainsMonoNerdFontMono-Regular.ttf','assets/fonts/JetBrainsMonoNL-Regular.ttf']:
        p=assets/name
        p.parent.mkdir(parents=True,exist_ok=True)
        p.write_text('font')
""")
            driver.chmod(0o755)
            for tool in ["cargo", "flutter", "codesign", "xattr", "xcodebuild"]:
                (tools / tool).symlink_to(driver)
            log = root / "tools.log"
            env = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}",
                       CET_TEST_TOOL_LOG=str(log), CET_TEST_ROOT=str(root))
            # Packaging adds ~/.cargo/bin to PATH; a test-local bash function
            # keeps the invocation isolated without changing HOME or real tools.
            env["BASH_FUNC_cargo%%"] = '() { "$CET_TEST_ROOT/tools/cargo" "$@"; }'
            result = subprocess.run(["bash", str(root / "scripts/build-macos-app.sh"), "debug"],
                                    env=env, text=True, capture_output=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            app = root / "app/build/macos/Build/Products/Debug/cet_app.app"
            cli = app / "Contents/MacOS/cet"
            self.assertTrue(cli.is_file(), "normal app must contain the desktop cet CLI")
            self.assertTrue(os.access(cli, os.X_OK), "bundled CLI must be executable")
            self.assertEqual(cli.read_bytes(), (root / "target/debug/cet").read_bytes())
            calls = log.read_text().splitlines()
            self.assertTrue(any("-p cet --bin cet" in line for line in calls), calls)
            signed_cli = next(i for i, line in enumerate(calls)
                              if line.startswith("codesign ") and line.endswith("/Contents/MacOS/cet"))
            signed_app = next(i for i, line in enumerate(calls)
                              if line.startswith("codesign ") and "--deep --sign" in line)
            self.assertLess(signed_cli, signed_app, "sign nested CLI before sealing app")


if __name__ == "__main__":
    unittest.main()
