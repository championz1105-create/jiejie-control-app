#!/bin/bash
# Shared unsigned-IPA build for any macOS CI (GitHub Actions, Codemagic,
# CircleCI, Semaphore, Groundbox). No secrets, no signing, no personal data.
set -euo pipefail
cd "$(dirname "$0")/.."

xcodebuild -version
swift --version

command -v xcodegen >/dev/null 2>&1 || brew install xcodegen
command -v rg >/dev/null 2>&1 || brew install ripgrep

export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:/usr/local/opt/rustup/bin:$PATH"
if ! command -v rustup >/dev/null 2>&1; then
  brew install rustup
fi
rustup toolchain install 1.95.0 --profile minimal
rustup target add --toolchain 1.95.0 aarch64-apple-ios aarch64-apple-ios-sim

(cd Vendor/skydive-ios && python3 Scripts/bootstrap.py)
(cd Vendor/skydive-ios && RUSTUP_TOOLCHAIN=1.95.0 bash Scripts/build-glide-pairing.sh)

xcodegen generate
xcodebuild -resolvePackageDependencies \
  -project JieJieControl.xcodeproj -scheme JieJieControl

xcodebuild \
  -project JieJieControl.xcodeproj \
  -scheme JieJieControl \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build \
  -skipMacroValidation \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

APP=$(find build -name 'JieJieControl.app' -path '*Release-iphoneos*' | head -1)
echo "app: $APP"
test -n "$APP"
rm -rf Payload JieJieControl-unsigned.ipa
mkdir -p Payload
cp -R "$APP" Payload/
zip -qry JieJieControl-unsigned.ipa Payload
python3 - <<'PY'
import plistlib, zipfile
with zipfile.ZipFile("JieJieControl-unsigned.ipa") as z:
    names = z.namelist()
    assert not any(n.endswith(".appex/Info.plist") for n in names), "app extension embedded"
    info = [n for n in names if n.endswith(".app/Info.plist")][0]
    plist = plistlib.loads(z.read(info))
    print("bundle id:", plist.get("CFBundleIdentifier"))
    print("minimum iOS:", plist.get("MinimumOSVersion"))
    assert plist.get("CFBundleIdentifier") == "com.jiejiecontrol.app"
    assert "NSMicrophoneUsageDescription" not in plist, "mic permission present"
    assert "NSPhotoLibraryUsageDescription" not in plist, "photo permission present"
PY
shasum -a 256 JieJieControl-unsigned.ipa | tee SHA256SUMS
ls -lh JieJieControl-unsigned.ipa
