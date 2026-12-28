#!/bin/bash
# 手动构建（aapt2 + javac + d8 + zipalign + apksigner），无 Gradle，低内存
set -eo pipefail
cd "$(dirname "$0")"
ROOT=$PWD
export JAVA_HOME=$ROOT/toolchain/jdk
export PATH=$JAVA_HOME/bin:$PATH
BT=$ROOT/toolchain/sdk/build-tools/34.0.0
ANDROID_JAR=$ROOT/toolchain/sdk/platforms/android-34/android.jar
OUT=$ROOT/build
rm -rf "$OUT" && mkdir -p "$OUT/gen" "$OUT/classes" "$OUT/dex"

echo "== aapt2 compile/link =="
$BT/aapt2 compile --dir app/res -o "$OUT/res.zip"
$BT/aapt2 link -o "$OUT/unsigned.apk" -I "$ANDROID_JAR" \
  --manifest app/AndroidManifest.xml -A app/assets \
  --java "$OUT/gen" "$OUT/res.zip"

echo "== OCR 依赖 (Tesseract4Android) =="
mkdir -p "$OUT/tess" "$OUT/lib/arm64-v8a" "$OUT/lib/armeabi-v7a"
cd "$OUT/tess" && unzip -qo "$ROOT/deps/tesseract4android-4.9.0.aar" classes.jar "jni/arm64-v8a/*" "jni/armeabi-v7a/*" && cd "$ROOT"
cp "$OUT/tess/jni/arm64-v8a/"*.so "$OUT/lib/arm64-v8a/"
cp "$OUT/tess/jni/armeabi-v7a/"*.so "$OUT/lib/armeabi-v7a/"

echo "== javac =="
find app/src "$OUT/gen" -name '*.java' > "$OUT/sources.txt"
javac -encoding UTF-8 -source 8 -target 8 -classpath "$ANDROID_JAR:$OUT/tess/classes.jar" \
  -d "$OUT/classes" @"$OUT/sources.txt"

echo "== d8 =="
$BT/d8 --lib "$ANDROID_JAR" --min-api 26 --output "$OUT/dex" $(find "$OUT/classes" -name '*.class') "$OUT/tess/classes.jar"

echo "== 打包 dex 与 native 库 =="
cd "$OUT/dex" && zip -q ../unsigned.apk classes.dex && cd "$OUT" && zip -qr unsigned.apk lib && cd "$ROOT"
$BT/zipalign -f 4 "$OUT/unsigned.apk" "$OUT/aligned.apk"

echo "== 签名 =="
if [ ! -f "$ROOT/keystore/medicine-box.jks" ]; then
  mkdir -p "$ROOT/keystore"
  keytool -genkeypair -keystore "$ROOT/keystore/medicine-box.jks" -alias medicinebox \
    -keyalg RSA -keysize 2048 -validity 10000 \
    -storepass ${KEYSTORE_PASSWORD:-change-me} -keypass ${KEYSTORE_PASSWORD:-change-me} \
    -dname "CN=Family Medicine Box, O=moxue, C=CN"
  echo "已生成新 keystore（密码见 build.sh，后续升级必须用同一签名）"
fi
mkdir -p ~/workspace/your_files
$BT/apksigner sign --ks "$ROOT/keystore/medicine-box.jks" \
  --ks-pass pass:${KEYSTORE_PASSWORD:-change-me} --key-pass pass:${KEYSTORE_PASSWORD:-change-me} \
  --out "$OUT/family-medicine-box-v1.2.apk" "$OUT/aligned.apk"
cp "$OUT/family-medicine-box-v1.2.apk" ~/workspace/your_files/家庭药箱-v1.2.apk

echo "== 验证 =="
$BT/apksigner verify --verbose "$OUT/family-medicine-box-v1.2.apk" | head -5
$BT/aapt2 dump badging "$OUT/family-medicine-box-v1.2.apk" | head -8
ls -lh ~/workspace/your_files/家庭药箱-v1.2.apk
