# IncredibleHulkiOS

**The Incredible Hulk for Xbox 360, statically recompiled to native ARM64 for iOS with direct Metal rendering.**

ReXGlue translates the game's executable. The app reads levels, movies and sound from the player's own disc image. This repository contains the build scripts, host code and patches. Keep the image, generated sources, compiled app, signing material and shader recordings private.

The game is also in [Xenith](https://github.com/ibuhs/Xenith), one app for all of these ports.

## Contents

[Status](#status) · [How it works](#how-it-works) · [What you need](#what-you-need) · [Build](#build) · [Install and run](#install-and-run) · [Controls](#controls-hud-and-settings) · [Performance](#performance) · [Technical notes](#technical-notes) · [Repository layout](#repository-layout) · [License](#license)

## Status

| Area | Observed behavior |
| --- | --- |
| macOS | Logos, movies, title, menus, a new game through the first mission, open-world Manhattan, and a save continued after a relaunch. All 80 missions of the game's own list and the six levels, the multiplayer arenas included, were opened and played for about a minute each by a script |
| Xenith on macOS | Started twice in one process with Assassin's Creed III in between. Each start returned to the library |
| iPhone Duo | One session of 6 minutes 48 seconds, the first launch: 30 FPS in play, no crash |
| Disc | The executable's hash verified |

### Known issues

- One unattended Mac session crashed in mission 33 after about 40 seconds of play: a physics thread called through a shape that no longer had a function table. The cause is not proven. The game now has a [guard and memory fences](#physics-threads) there.
- The story has not been played through. Missions were opened by command, not completed.
- The multiplayer arenas open, but online play needs Xbox LIVE.

## How it works

```mermaid
flowchart LR
  ISO[Disc image] --> V[Verify and stage]
  V --> X[default.xex]
  X --> R[ReXGlue] --> C[C++] --> A[ARM64 app]
  ISO --> A
  A --> M[XeniOS Metal renderer]
```

| Component | Role |
| --- | --- |
| CPU | ReXGlue 0.13.1 translates PowerPC functions ahead of time |
| GPU | The Metal driver translates Xbox 360 shaders and records pipelines |
| System | The patched runtime handles guest memory, files and input. RemoteIO plays sound on iOS |

## What you need

Use an Apple Silicon Mac with Xcode, the iPhoneOS SDK, CMake 3.25 or later, Ninja, Python 3, the ReXGlue 0.13.1 ARM64 SDK, MoltenVK and a Release Ninja build of XeniOS. The Metal driver requires iOS 26 or later. Use your own development signing identity and provisioning profile.

### Verified disc revision

| Title ID | Media ID | Version | Disc |
| --- | --- | --- | --- |
| 534507F1 | 347A80F6 | 0.0.0.1 | 1 of 1 |

[disc-manifest.json](disc-manifest.json) pins the executable hash.

## Build

Run from the project root. Use a private working directory under `local/`.

### 1. Translate the game code

```sh
rexglue_sdk='/path/to/extracted/rexglue-sdk'
iso='/path/to/The Incredible Hulk.iso'
python3 stage.py "$iso"
(cd local && "$rexglue_sdk/bin/rexglue" codegen hulk_manifest.toml)
```

`stage.py` verifies the disc and extracts `default.xex`. Codegen translates about 243,800 functions.

### 2. Build the iOS runtime

The released ReXGlue 0.13.1 libraries target macOS, so the runtime is built from source with the [runtime patches](runtime-patches) applied. Set `moltenvk_ios` to the full path of `static/MoltenVK.xcframework/ios-arm64/libMoltenVK.a` in the MoltenVK package.

```sh
git clone --branch v0.13.1 --recurse-submodules \
  https://github.com/rexglue/rexglue-sdk.git local/rexglue-source
for patch in runtime-patches/*.patch; do
  git -C local/rexglue-source apply "$PWD/$patch" || exit 1
done
moltenvk_ios='/path/to/ios-arm64/libMoltenVK.a'
ios_sdk=$(xcrun --sdk iphoneos --show-sdk-path)
cmake -S local/rexglue-source -B local/rexglue-source/out/build/ios-arm64 -G Ninja \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 \
  -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY -DCMAKE_MACOSX_BUNDLE=OFF \
  -DCMAKE_BUILD_TYPE=Release -DREXGLUE_BUILD_TESTS=OFF -DREXGLUE_ENABLE_TRACY=OFF \
  -DIconv_IS_BUILT_IN=OFF -DIconv_LIBRARY="$ios_sdk/usr/lib/libiconv.tbd" \
  -DREXGLUE_IOS_MOLTENVK_LIBRARY="$moltenvk_ios"
cmake --build local/rexglue-source/out/build/ios-arm64 --parallel 8 --target \
  rexapp rexxam rexxbdm rexfilesystem rexapu rexhid rexui rexgpu-xenos-vulkan \
  rexapu-sdl3 rexhid-sdl3 rexui-sdl3
```

The app expects the finished `.dylib` files in `local/rexglue-source/out/ios-arm64`.

### 3. Build the Metal driver

Build XeniOS for iOS first. The driver applies the [renderer patches](metal-driver/patches) to local copies of the affected source files. When Xcode has replaced the SDK version the XeniOS build was configured with, the scripts use the installed SDK.

```sh
XENIOS_SOURCE='/path/to/XeniOS' \
XENIOS_BUILD='/path/to/XeniOS/ios-release-build' \
REXGLUE_SDK="$rexglue_sdk" \
  metal-driver/build-ios.sh
```

The result is `local/xenios-gpu/ios/librexgpu-xenos-metal.dylib`.

### 4. Build the app

```sh
cmake -S ios-app -B local/build-ios -G Ninja \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 \
  -DCMAKE_BUILD_TYPE=Release -DREXGLUE_RECOMP_OPTIMIZATION=O1 \
  -DREXGLUE_SDK="$rexglue_sdk" -DREXGLUE_IOS_SOURCE="$PWD/local/rexglue-source" \
  -DHULK_METAL_DRIVER="$PWD/local/xenios-gpu/ios/librexgpu-xenos-metal.dylib"
cmake --build local/build-ios --parallel 8
```

Place your own recorded `534507F1.xsh` and `534507F1.metal.xpso` in `local/shader-store/` before configuring to bundle them. Without recordings the app builds each pipeline on first use. See [Shader compilation](#shader-compilation).

### Windowed macOS build for testing

Build XeniOS for macOS with Ninja and LTO disabled. Set `XENIOS_SOURCE` and `XENIOS_BUILD` to the source and Mac build directories, respectively.

```sh
REXGLUE_SDK="$rexglue_sdk" sh metal-driver/build-mac.sh
cmake -S local -B local/build-mac -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DREXGLUE_RECOMP_OPTIMIZATION=O1 \
  -Drexglue_DIR="$rexglue_sdk/lib/cmake/rexglue"
cmake --build local/build-mac --parallel 8
cp local/xenios-gpu/librexgpu-xenos-metal.dylib local/build-mac/
local/build-mac/hulk --app.root="$PWD/local/mac-run" --title.game_root="$iso" \
  --gpu.driver=metal --apu.mute=true --ui.fullscreen=false --hid.shared_pads=true --kernel.headless=true
```

`HULK_INPUT=<file>` attaches a scripted gamepad that plays the commands written to that file ([input_script.cpp](mac-app/input_script.cpp)). The Mac build also accepts test commands there, such as `cmd missions` and `cmd level 1 26` ([test_commands.cpp](mac-app/test_commands.cpp)).

## Install and run

Sign the libraries in `local/build-ios/hulk.app/Frameworks` first. Embed a development profile for `org.hulkrecomp.ios` and sign the app with matching entitlements. Install the signed app on the provisioned device. Use Finder file sharing to put the disc in the app's Documents folder as `The Incredible Hulk.iso`. Preserve the spaces.

## Controls, HUD and settings

Use a gamepad or the touch controls. Press Start at the title, then A. In play the left stick moves Hulk and the right stick turns the camera. X and Y attack, A jumps and Start pauses. The overlay includes a movable control layout, Fit and Fill modes, frame rate, memory and thermal status.

In Settings, **Background shader compilation** takes effect after fully closing and reopening the game. It defaults to off. Turning it on can reduce pauses when new effects appear, but some draws still have to wait and effects can briefly look wrong. Both modes prebuild recorded pipelines at launch.

## Performance

The game runs at its own cap of 30 frames per second.

On an iPhone Duo, first launch, 6 minutes 48 seconds, thermal level 1:

| Measurement | Result |
| --- | --- |
| Last 32 windows of 300 frames, about 5 minutes 20 seconds | Mean 29.98 FPS; 31 at 29.9 or more, the lowest 29.7 |
| Longest frame in those windows | 134 ms; 4 of 9,600 frames over 50 ms |
| The 7 windows before them, with startup and two short interruptions | 25.1–30.0 FPS |
| GPU busy in the last 32 windows | 23–43% |
| Processor | 0.5–0.8 cores busy in most samples |
| Memory | At most 1.2 GB used, 2.2 GB left |
| Building the 678 stored pipelines, first launch | 5.6 s |

The app left the foreground twice for about a second and returned to 30 FPS. A longer stay in the background was not tried on the phone.

On an Apple Silicon Mac, muted, three copies of the game played all missions and levels at the same time for about 55 minutes. Their 842 windows of 300 frames, loading included, averaged 29.5 FPS, and 746 of them measured 29.5 FPS or more. Alone, the first mission measured 29.6–30.0 FPS and the city 29.7–30.0 FPS, with the GPU 7–15% busy.

## Technical notes

The [manifest](hulk_manifest.toml) translates `vexptefp` exactly and holds the instruction hooks described below. The game has no `setjmp` or `longjmp`, and no functions or jump tables had to be declared. [game_fixes.cpp](game_fixes.cpp) holds the hooks into the game's code.

### Memory limit

By default the runtime limits a title to 480 MiB. Under that limit the threads of the movie player could not be created, and the SEGA logo stayed on the screen for ever. Both hosts pass `--runtime.title_memory_mb=0`.

### Waiting for the GPU

The Direct3D library in the game checks whether the GPU has caught up with `sub_8287B230` and calls it again at once while the answer is "not yet". Its pauses translate to nothing, so a waiting thread would spin a whole core. The hook yields to other threads for the first millisecond of a wait and then sleeps 0.1 ms between checks.

A thread in this loop never reaches the kernel call in which the runtime ends threads, so the app did not close. The hook now ends the thread itself when it has been asked to stop, and the Mac build exits in 0.6 seconds.

### Physics threads

Havok's worker threads mark a shared structure as built with a single byte and wait for that byte in a loop, with no memory barrier on either side. The console's cores keep their loads and stores in order, the iPhone's and the Mac's do not. Fences now stand before the store and after each wait. In the one crash seen, a worker called through a shape whose function table was empty. A hook on `sub_8293E170` answers such a pair with "too far apart" and logs it. The mission was repeated four times without these changes and six times with them. The crash did not come back in either case and the hook never logged a skipped pair, so it is not known whether this was the cause.

### Sound files

FMOD keeps the state of a streamed file in one word that several threads change with separate loads and stores. In another game with the same library a lost change left a sound waiting for ever. The 18 stores are replaced with atomic changes. The fault was not seen in this game.

### Sound pacing, controllers and thread names

Requests for XAudio buffers are spaced 5 ms apart, empty controller ports are asked every 500 ms, and names given to a thread before it has started are dropped, as they can free the same text twice in the runtime.

### Shader compilation

The app merges bundled recordings into its cache and displays **Preparing shaders** while Metal builds stored pipelines. A previously unseen shader can pause the game on first use. The store recorded so far holds 521 shaders and 684 pipelines. The phone session added 6 of each to the Mac's recording. On macOS it is under `~/Library/Caches/rexgpu-xenos-metal/shaders/shareable/`. Use [the merge tool](tools/merge_shader_store.py) with only this title's recordings. Keep the files private because they contain game code.

### Opening missions for testing

The Mac test build can list the levels (`cmd levels`) and missions (`cmd missions`), open any of them through the game's own mission control (`cmd level 1 26`), and keep health and rage full (`cmd god 1`). This is how shaders were recorded. The phone build does not contain these commands.

### Occlusion queries

The renderer's iOS default (`fast`) was compared with `strict` on the Mac, 12 pictures each in two arenas and the first mission with Hulk standing still. Both drew the same scenes. What changed from picture to picture was Hulk's own movement, fire and smoke, so the default is kept.

### Leaving the app

On iOS the app asks the Metal driver to finish its work and stop (`RexMetalSetPaused`) when it loses the foreground, and resumes it on return. On the Mac the scripted gamepad makes the same call: pauses of 5 s and 45 s each reported the GPU idle, and play went on afterwards.

### Runtime patches

| Patch | Purpose |
| --- | --- |
| [0001](runtime-patches/0001-darwin-vm-region.patch) | Memory region queries on Darwin |
| [0002](runtime-patches/0002-ios-runtime-build.patch) | Build the runtime libraries for iPhoneOS |
| [0003](runtime-patches/0003-ios-metal-presentation.patch) | Present through the UIKit window's Metal layer |
| [0004](runtime-patches/0004-ios-guest-memory.patch) | Guest memory backing on iOS |
| [0005](runtime-patches/0005-stream-large-disc-images.patch) | Read large disc images in chunks when a whole-file mapping fails |
| [0006](runtime-patches/0006-ios-gpu-timing.patch) | GPU timing for the HUD |
| [0007](runtime-patches/0007-sdl-display-pixel-density.patch) | Selectable output pixel density |
| [0008](runtime-patches/0008-integer-resolve-destinations.patch) | Correct integer-format render-target copies |
| [0009](runtime-patches/0009-readback-size-limit.patch) | `gpu.xenos.readback_resolve_max_kb` |
| [0010](runtime-patches/0010-idle-yield-sleep.patch) | Idle workers sleep instead of spinning |
| [0011](runtime-patches/0011-guest-memory-uploads-at-submission-start.patch) | `gpu.vulkan.upload_guest_memory_at_submission_start` |
| [0012](runtime-patches/0012-pause-gpu-while-inactive.patch) | Stop GPU work while the app is not active |
| [0013](runtime-patches/0013-resolve-to-texture.patch) | `gpu.xenos.resolve_to_texture` |
| [0014](runtime-patches/0014-no-placeholder-pipelines.patch) | No render-thread stalls for shader compilation |
| [0015](runtime-patches/0015-reset-gpu-ring-on-initialization.patch) | Reset both GPU ring positions when a ring is initialized again |
| [0016](runtime-patches/0016-memexport-readback-changed-words.patch) | Copy back only the words a shader export changed |
| [0017](runtime-patches/0017-stream-large-packages.patch) | Read large STFS packages in chunks when a whole-file mapping fails |

Patches 0008, 0009 and 0011–0016 apply to the Vulkan fallback. On Metal, the app calls `RexMetalSetPaused` when it loses foreground access.

## Repository layout

| Path | Contents |
| --- | --- |
| `ios-app/`, `ios-cpu/` | UIKit host, controls, audio and CPU build |
| `mac-app/` | Windowed test host and scripted SDL gamepad |
| `metal-driver/` | Renderer adapter, patches and build scripts |
| `tools/`, `templates/` | Disc verification, shader merging and registration template |
| `local/` | Ignored private build files |

## License

The runtime patches and registration template retain the [ReXGlue license](third-party/ReXGlue-LICENSE). The driver headers mirror XeniOS and Xenia interfaces and retain their [license notice](third-party/XeniOS-LICENSE). The game and its assets belong to their respective owners.
