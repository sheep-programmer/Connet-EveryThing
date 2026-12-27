#!/usr/bin/env python3
"""Prepare an isolated iOS workspace from the three locked dependency archives."""
import hashlib
import os
from pathlib import Path
import re
import shutil
import sys
import tarfile
import tomllib

PROJECT = Path(__file__).resolve().parent.parent
VERSIONS = {"netdev": "0.46.3", "netwatch": "0.19.3", "sysinfo": "0.37.2"}


def replace(path, before, after):
    text = path.read_text()
    if text.count(before) != 1:
        raise RuntimeError(f"Review iOS compatibility edits in {path.name}")
    path.write_text(text.replace(before, after))


def prepare(root):
    stage = root / "ios-core"
    stage.mkdir()
    for directory in ("crates", "bins"):
        shutil.copytree(PROJECT / directory, stage / directory,
                        ignore=shutil.ignore_patterns("target", ".git", "__pycache__"))
    lock = (PROJECT / "Cargo.lock").read_text()
    packages = tomllib.loads(lock)["package"]
    manifest = (PROJECT / "Cargo.toml").read_text() + "\n[patch.crates-io]\n"
    cache = Path(os.environ.get("CARGO_HOME", Path.home() / ".cargo")) / "registry/cache"
    for name, version in VERSIONS.items():
        checksum, = (p["checksum"] for p in packages if p["name"] == name and p["version"] == version)
        archive = next((p for p in cache.glob(f"*/{name}-{version}.crate")
                        if hashlib.sha256(p.read_bytes()).hexdigest() == checksum), None)
        if not archive:
            raise RuntimeError(f"Missing verified {name} {version}. Run cargo fetch --locked first")
        with tarfile.open(archive) as package:
            package.extractall(root, filter="data")
        (root / f"{name}-{version}").rename(root / name)
        manifest += f'{name} = {{ path = "../{name}" }}\n'
        lock, count = re.subn(r'source = "registry\+[^"]+"\nchecksum = "' + checksum + '"\n', '', lock)
        if count != 1:
            raise ValueError(f"unexpected lock entry for {name}")
    (stage / "Cargo.toml").write_text(manifest)
    (stage / "Cargo.lock").write_text(lock)

    # Use existing minimal networking paths on iOS. Do not require private
    # routing sockets, unsupported IPv6 flags or process descriptor enumeration.
    flags = root / "netdev/src/os/darwin/ipv6_addr_flags.rs"
    flags.write_text('''#[cfg(target_os = "ios")]
pub(crate) fn get_ipv6_addr_flags(_: &str, _: &std::net::Ipv6Addr) -> crate::interface::ipv6_addr_flags::Ipv6AddrFlags { Default::default() }
#[cfg(not(target_os = "ios"))]
mod native {
''' + flags.read_text() + '''
}
#[cfg(not(target_os = "ios"))]
pub(crate) use native::*;
''')
    cfg = root / "netwatch/build.rs"
    replace(cfg, 'posix_minimal: { target_os = "espidf" }',
            'posix_minimal: { any(target_os = "espidf", target_os = "ios") }')
    replace(cfg, 'not(any(target_os = "espidf", all(',
            'not(any(target_os = "espidf", target_os = "ios", all(')
    replace(cfg, 'target_os = "macos", target_os = "ios")', 'target_os = "macos")')
    apple = root / "sysinfo/src/unix/apple"
    net = apple / "network.rs"
    replace(net, ' RTM_IFINFO2,', ' ')
    replace(net, '== RTM_IFINFO2 as u8', '== libc::RTM_IFINFO2 as u8')
    for path, signature, body in [(net, 'fn update_networks(&mut self)', '{}'),
            (apple / "process.rs", 'pub(crate) fn open_files(&self) -> Option<usize>', '{ None }')]:
        replace(path, f'    {signature} {{',
                f'    #[cfg(target_os = "ios")]\n    {signature} {body}\n'
                f'    #[cfg(not(target_os = "ios"))]\n    {signature} {{')


if __name__ == "__main__":
    prepare(Path(sys.argv[1]).resolve(strict=True))
