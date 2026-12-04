#!/bin/sh
# Tests the Mac app (after build.sh): it calls its own functions against a
# throwaway server, as a separate copy, with nothing shown, spoken or played.
# Needs MG_NOTIFY_SERVER, MG_EMAIL, MG_EMAIL2, MG_PASSWORD (two verified
# accounts) and MG_KEY (the first one's API key), with one email sent to it.
cd "$(dirname "$0")"
id=com.matthewdovi.MGNotifyMacTest
t=build/test; rm -rf "$t"; mkdir -p "$t"
cp -R "build/dd/Build/Products/Debug/MG Notify.app" "$t/MG Notify Test.app" || exit 1
a="$t/MG Notify Test.app/Contents"; rm -f "$a/embedded.provisionprofile"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $id" "$a/Info.plist"
# Two sounds that can be added, and one that's too long.
python3 - "$a/Resources" <<'E'
import sys, wave
for name, seconds in (("short", 1), ("long", 40)):
    with wave.open(f"{sys.argv[1]}/{name}.wav", "wb") as w:
        w.setparams((1, 2, 22050, 0, "NONE", "")); w.writeframes(b"\0\0" * 22050 * seconds)
E
for n in short long; do afconvert -f AIFF -d BEI16 "$a/Resources/$n.wav" "$a/Resources/$n.aiff"; done
afconvert -f m4af -d aac "$a/Resources/short.wav" "$a/Resources/short.m4a"
rm "$a/Resources/short.wav" "$a/Resources/long.wav"
# In a sandbox of its own, with no pushes.
cat > "$t/test.entitlements" <<'E'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/><key>com.apple.security.network.client</key><true/></dict></plist>
E
codesign -f --deep -s - --entitlements "$t/test.entitlements" "$t/MG Notify Test.app" 2>/dev/null || exit 1
data=~/Library/Containers/$id/Data
MG_NOTIFY_TEST=1 "$a/MacOS/MG Notify" -MGNotifySkipNotificationPrompt > "$t/out.txt" 2>&1 &
i=0; while [ $i -lt 180 ] && kill -0 $! 2>/dev/null; do sleep 1; i=$((i+1)); done
kill $! 2>/dev/null
cp -R "$data/tmp/shots" "$t/" 2>/dev/null
rm -rf "$data/tmp/shots" "$data/Library/Sounds" "$data/Library/Preferences/$id.plist"
defaults delete "$data/Library/Preferences/$id" 2>/dev/null
grep -a "^TEST" "$t/out.txt" || tail -20 "$t/out.txt"
! grep -qa "^TEST FAIL" "$t/out.txt" && grep -qa "^TEST done" "$t/out.txt"
