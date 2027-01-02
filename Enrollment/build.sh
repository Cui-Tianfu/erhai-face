#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
ort=$(brew --prefix onnxruntime)
src=Sources/erhai-face
app='build/staging.noindex/人脸录入.app'
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" build/AppIcon.iconset
swift Enrollment/Icon.swift
iconutil -c icns build/AppIcon.iconset -o "$app/Contents/Resources/AppIcon.icns"
cp Enrollment/Info.plist "$app/Contents/"
clang -O2 -I"$ort/include/onnxruntime" -c "$src/ort_shim.c" -o build/guide.o
inputs=(-O -import-objc-header "$src/ort_shim.h" "$src/FaceEngine.swift" "$src/Config.swift" Enrollment/Guide.swift build/guide.o -L"$ort/lib" -lonnxruntime -Xlinker -rpath -Xlinker "$ort/lib")
swiftc "${inputs[@]}" Enrollment/App.swift -o "$app/Contents/MacOS/Enroll"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
if [[ -f Enrollment/Tests/main.swift ]]; then
    swiftc "${inputs[@]}" Enrollment/Tests/main.swift -o build/check-guide
    build/check-guide "$@"
fi
