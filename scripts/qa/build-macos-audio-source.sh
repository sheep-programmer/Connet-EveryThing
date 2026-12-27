#!/usr/bin/env bash
# Test-only app; never included in CET. Start with open -n -W -a "$output".
set -euo pipefail
repo="$(cd "$(dirname "$0")/../.." && pwd)"
output="${1:-/tmp/CET Audio QA.app}"
mkdir -p "$output/Contents/MacOS" "$output/Contents/Resources"
cat > "$output/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>CETAudioQA</string>
<key>CFBundleIdentifier</key><string>dev.cet.qa.audio-source</string>
<key>CFBundleName</key><string>CET Audio QA</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
python3 - "$output/Contents/Resources/test-tone.wav" <<'PY'
import math
import struct
import sys
import wave

with wave.open(sys.argv[1], "wb") as output:
    output.setparams((2, 2, 48000, 0, "NONE", "not compressed"))
    frames = bytearray()
    for index in range(48000 * 2):
        value = round(8000 * math.sin(2 * math.pi * 440 * index / 48000))
        frames.extend(struct.pack("<hh", value, value))
    output.writeframes(frames)
PY
xcrun swiftc "$repo/scripts/qa/macos-system-audio-source.swift" \
  -o "$output/Contents/MacOS/CETAudioQA"
codesign --force --sign - "$output"
printf '%s\n' "$output"
