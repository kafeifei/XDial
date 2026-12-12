#!/usr/bin/env bash
# Builds the personal arm64 preview. Keep the signing key for in-place updates.
set -euo pipefail
cd "$(dirname "$0")/.."
bash scripts/check-purity.sh
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-$ANDROID_HOME/ndk/28.0.13004108}"
if [[ -z "${JAVA_HOME:-}" && -x /usr/libexec/java_home ]]; then
    export JAVA_HOME="$(/usr/libexec/java_home -v 17)"
fi
export PATH="$(go env GOPATH)/bin:$JAVA_HOME/bin:$PATH"
out="$PWD/build/android"
mkdir -p "$out"
aar="$out/libbox.aar"
if [[ ! -f "$aar" || -n "$(find core go.mod go.sum android/build.sh -newer "$aar" -print -quit)" ]]; then
    gomobile bind -target=android/arm64 -androidapi 28 -javapkg=io.nekohasekai \
        -trimpath -ldflags="-s -w -buildid= -checklinkname=0" \
        -tags with_gvisor,with_quic,with_wireguard,with_utls,with_tailscale,with_openconnect \
        -o "$out/next.aar" github.com/sagernet/sing-box/experimental/libbox ./core/xdialbox
    mv "$out/next.aar" "$aar"
fi
gradle="${GRADLE:-gradle}"
if ! command -v "$gradle" >/dev/null; then
    for exe in "$HOME"/.gradle/wrapper/dists/gradle-8.11.1-bin/*/gradle-8.11.1/bin/gradle; do
        [[ ! -x "$exe" ]] || gradle="$exe"
    done
fi
export XDIAL_ANDROID_BUILD="${XDIAL_ANDROID_BUILD:-$(date +%s)}"
"$gradle" -p android :app:assembleRelease

keys="${XDIAL_ANDROID_KEYS:-$HOME/.android/xdial-preview}"
(
    umask 077
    mkdir -p "$keys"
    if [[ ! -f "$keys/release.p12" ]]; then
        [[ -f "$keys/password" ]] || openssl rand -hex 32 >"$keys/password"
        keytool -genkeypair -alias xdial -keyalg RSA -keysize 3072 -validity 10000 \
            -keystore "$keys/release.p12" -storetype PKCS12 -storepass:file "$keys/password" \
            -dname "CN=XDial Android Preview"
    fi
)
signer="$ANDROID_HOME/build-tools/35.0.0/apksigner"
version="$(sed -n "s/^[[:space:]]*versionName '\\([^']*\\)'.*/\\1/p" android/app/build.gradle)"
apk="$out/XDial-${version:?missing versionName}-arm64.apk"
"$signer" sign --ks "$keys/release.p12" --ks-pass "file:$keys/password" --ks-key-alias xdial \
    --out "$apk" android/app/build/outputs/apk/release/app-release-unsigned.apk
"$signer" verify --verbose "$apk"
echo "$apk"
