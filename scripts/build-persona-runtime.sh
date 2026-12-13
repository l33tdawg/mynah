#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
rev=d81235049
root="$PWD/.build/persona-$rev"
archive="$root/source.tar.gz"
mkdir -p "$root"
if [[ ! -f "$archive" ]]; then
  curl -fLsS --retry 3 "https://codeload.github.com/ggml-org/llama.cpp/tar.gz/$rev" -o "$archive.part"
  mv "$archive.part" "$archive"
fi
echo "f3ecec638b8793e6679fe2064b286efcd78a89fdab53fa59d2196a47a3d05ba6  $archive" | shasum -a 256 -c -
tar xzf "$archive" -C "$root"
cmake -S "$root/llama.cpp-$rev" -B "$root/build" -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF -DGGML_METAL_EMBED_LIBRARY=ON \
  -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF \
  -DLLAMA_OPENSSL=OFF -DLLAMA_CURL=OFF
cmake --build "$root/build" --target llama-server -j 10
cp "$root/build/bin/llama-server" .build/llama-server
cp "$root/llama.cpp-$rev/LICENSE" .build/llama-LICENSE
