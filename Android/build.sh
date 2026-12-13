#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
: "${ANDROID_HOME:?Set ANDROID_HOME or supply ANDROID_JAR and BUILD_TOOLS via an SDK root}"
tools=${BUILD_TOOLS:-"$ANDROID_HOME/build-tools/35.0.0"}
api=${ANDROID_JAR:-"$ANDROID_HOME/platforms/android-35/android.jar"}
out="$PWD/../Build/Android"
umask 077
mkdir -p "$out/classes" "$out/dex"
"$tools/aapt2" compile --dir res -o "$out/res.zip"
"$tools/aapt2" link -I "$api" --manifest AndroidManifest.xml -o "$out/unsigned.apk" "$out/res.zip"
javac -encoding UTF-8 --release 11 -classpath "$api" -d "$out/classes" src/*.java
"$tools/d8" --min-api 26 --lib "$api" --output "$out/dex" "$out"/classes/local/macextend/ink/*.class
(cd "$out/dex" && zip -q ../unsigned.apk classes.dex)
"$tools/zipalign" -f 4 "$out/unsigned.apk" "$out/aligned.apk"
key="${INK_KEYSTORE:-$HOME/.android/debug.keystore}"
if [[ ! -f "$key" ]]; then
    mkdir -p "$(dirname "$key")"
    keytool -genkeypair -keystore "$key" -alias androiddebugkey -storepass android -keypass android \
        -keyalg RSA -keysize 2048 -validity 10000 -dname 'CN=Android Debug'
fi
"$tools/apksigner" sign --ks "$key" --ks-pass pass:android --ks-key-alias androiddebugkey \
    --out "$out/MacExtend-Ink.apk" "$out/aligned.apk"
"$tools/apksigner" verify --verbose "$out/MacExtend-Ink.apk"
