# Bundled English speech recognition

Jotring uses Cactus 4.1.4 with the Whistle speech recognition model. Both artifacts are published by Cactus Compute under Apache License 2.0. The engine license is in LICENSE. The model license is in model/LICENSE.

The Android host links the arm64 library privately. The iOS host runs the publisher’s WebAssembly build in WebKit because the native iOS archive in this release declares a minimum of iOS 27.2. Both hosts supply mono 16 kHz PCM locally.

- [Runtime release files at the pinned revision](https://huggingface.co/Cactus-Compute/cactus/tree/f4ab2741203a282c6e7b89983de2b5e5b2e805a8/releases/4.1.4)
- [Model files at the pinned revision](https://huggingface.co/Cactus-Compute/Whistle/tree/88cb00eeb8928ddbcd410b491584f938ba030b07)

## SHA-256
    9be7eb25b1d89180495d04a0d2c27053f282dac85add50cacc48d73302819d9d  cactus.h
    67dbd7b856a3e9d8b0fbb68f0c59592e7572cf859238ba7f3074f74b6fa9a5da  android-arm64/libcactus.a
    707341e44776ab0eb8dfc8f6a579ed5ac41e2ffc6419a18012f61619a6dfc70c  wasm/cactus.js
    fae56a5aae883224e8b196d2bc2fcd6ba1db5347ed2fcfd733f545775c7d3be0  wasm/cactus.wasm
    b6e02f048568ac5d01a2042556c658061e699acbc0aa2a1439f52f3d461dffeb  model/whistle.cact
