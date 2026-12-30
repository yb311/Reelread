#!/bin/bash
# Builds Tools/llama-server, which writes notes and answers questions on the Mac itself, from a
# fixed version and using nothing but system libraries. Only needed to update it. MIT license.
# Speech is recognised by WhisperKit, a Swift package Xcode fetches by itself.
# Needs Xcode, and `cmake` and `ninja` on the PATH.
# Usage: Scripts/build-engines.sh [work folder]
set -euo pipefail

LLAMA=v1.2.0 LLAMA_COMMIT=7b923e60af99239b876f33c192b736623ab573cf
TARGET=15.0

tools=$(cd "$(dirname "$0")/.." && pwd)/Tools
work=${1:-$(mktemp -d)}
mkdir -p "$work" "$tools"
cd "$work"

[ -d llama ] || git -c advice.detachedHead=false clone -q --depth 1 --branch $LLAMA https://github.com/ggml-org/llama.cpp llama
[ "$(git -C llama rev-parse HEAD)" = $LLAMA_COMMIT ] || { echo "llama.cpp is not the expected version"; exit 1; }

# GGML_NATIVE is off, so that the result does not depend on the Mac it is built on.
{
    cmake -S llama -B out -G Ninja -DCMAKE_BUILD_TYPE=Release "-DCMAKE_OSX_DEPLOYMENT_TARGET=$TARGET" -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF -DGGML_BLAS=ON -DGGML_BLAS_VENDOR=Apple -DGGML_ACCELERATE=ON \
        -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_OPENSSL=OFF \
        -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF
    cmake --build out --target llama-server
} > build.log 2>&1 || { tail -25 build.log; exit 1; }
strip out/bin/llama-server
cp out/bin/llama-server "$tools/llama-server"
codesign --force --sign - "$tools/llama-server"
{
    echo "Reelread contains llama.cpp $LLAMA (https://github.com/ggml-org/llama.cpp), under the MIT license and unchanged."
    echo "It runs as a separate program, Contents/MacOS/llama-server. Build script: Scripts/build-engines.sh"
    echo "It also contains WhisperKit and SpeakerKit (https://github.com/argmaxinc/argmax-oss-swift), under the MIT license."
    echo "The models are downloaded separately: Whisper by OpenAI (MIT), SpeakerKit by argmax, based on pyannote (CC BY 4.0),"
    echo "Gemma by Google (Apache 2.0)."
    printf '\n\n===== llama.cpp =====\n\n'; cat llama/LICENSE
    for license in llama/licenses/LICENSE-*; do [ -f "$license" ] && { printf '\n\n===== %s =====\n\n' "${license##*LICENSE-}"; cat "$license"; }; done
    printf '\n\n===== WhisperKit and SpeakerKit =====\n\n'; curl -fsSL https://raw.githubusercontent.com/argmaxinc/argmax-oss-swift/v1.2.0/LICENSE
} > "$tools/EngineLicenses.txt"
otool -L "$tools/llama-server"
ls -l "$tools"
