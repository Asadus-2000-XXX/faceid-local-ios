#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Resources Vendor
fetch() {
    local url=$1 dest=$2 mode=$3 sum=$4
    if [[ -f "$dest" ]] && printf '%s  %s\n' "$sum" "$dest" | shasum -a "$mode" -c - >/dev/null; then return; fi
    curl --fail --location --silent --show-error --retry 2 --max-time 150 -o "$dest.tmp" "$url"
    printf '%s  %s\n' "$sum" "$dest.tmp" | shasum -a "$mode" -c -
    mv "$dest.tmp" "$dest"
}
zoo='https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models'
fetch "$zoo/face_detection_yunet/face_detection_yunet_2023mar.onnx" Resources/yunet.onnx 256 8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4
fetch "$zoo/face_recognition_sface/face_recognition_sface_2021dec.onnx" Resources/sface.onnx 256 0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79
fetch 'https://storage.openvinotoolkit.org/repositories/open_model_zoo/public/2022.1/anti-spoof-mn3/anti-spoof-mn3.onnx' Resources/pad.onnx 384 6de4534964b723397b3e8c995cadcf43bc007cc2f9930b95ae25f76adccece5d1d4d058d0b15117b9e4a9f758424f92a
if [[ ! -d Vendor/opencv2.framework ]]; then
    scratch=$(mktemp -d)
    trap 'rm -rf "$scratch"' EXIT
    fetch 'https://github.com/opencv/opencv/releases/download/4.12.0/opencv-4.12.0-ios-framework.zip' "$scratch/cv.zip" 256 86b42c9f141cd9169b91be2fc380b0e556a88a95c98ccc8e7aef8349ab74cf70
    ditto -x -k "$scratch/cv.zip" "$scratch/unpacked"
    lib=$(find "$scratch/unpacked" -type d -name opencv2.framework | grep -v 'simulator' | head -n 1)
    test -n "$lib"
    ditto "$lib" Vendor/opencv2.framework
fi
cp ci/NOTICE.txt Resources/NOTICE.txt
