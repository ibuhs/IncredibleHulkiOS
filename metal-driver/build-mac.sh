#!/bin/sh
# Builds librexgpu-xenos-metal.dylib for macOS from the XeniOS graphics sources and this driver.
#   XENIOS_SOURCE   XeniOS source tree
#   XENIOS_BUILD    XeniOS macOS build tree (Ninja, Release, LTO off)
#   REXGLUE_SDK     ReXGlue 0.13.1 macOS SDK            (default local/rexglue-sdk)
#   REXGLUE_SOURCE  patched ReXGlue 0.13.1 source tree  (default local/rexglue-source)
# The library lands in local/xenios-gpu/.
set -e
D=$(cd "$(dirname "$0")" && pwd); L=$(dirname "$D")
XS=${XENIOS_SOURCE:?set XENIOS_SOURCE to the XeniOS source tree}
XB=${XENIOS_BUILD:?set XENIOS_BUILD to the XeniOS macOS build tree}
SDK=${REXGLUE_SDK:-$L/local/rexglue-sdk}; RS=${REXGLUE_SOURCE:-$L/local/rexglue-source}
G=$L/local/xenios-gpu; OBJ=$G/mac-objs; LIB=$XB/obj/macOS
mkdir -p "$OBJ"
python3 $D/recompile.py $XB $D/shim $OBJ | tail -3
FLAGS=$(python3 $D/flags.py $XB xenia-gpu ucode.cc)
cd $XB
eval /usr/bin/c++ -I$D/shim $FLAGS -c $D/shim/host_shim.cc -o $OBJ/host_shim.o
/usr/bin/cc -arch arm64 -O2 -I$XS/third_party -I$XS/third_party/stb -c $D/shim/stb_image_write.c -o $OBJ/stb_image_write.o
eval /usr/bin/c++ -x objective-c++ -I$D/shim $FLAGS -std=gnu++23 -I$RS/include -I$SDK/include -Wno-error -c $D/metal_driver.mm -o $OBJ/metal_driver.o
eval /usr/bin/c++ -x objective-c++ $FLAGS -std=gnu++23 -I$D -I$SDK/include -Wno-error -c $D/imgui_overlay.mm -o $OBJ/imgui_overlay.o
/usr/bin/c++ -dynamiclib -arch arm64 -mmacosx-version-min=15.0 -install_name @rpath/librexgpu-xenos-metal.dylib \
  -o $G/librexgpu-xenos-metal.dylib $OBJ/*.o \
  $LIB/libxenia-ui-metal.a $LIB/libxenia-ui.a $LIB/libxenia-base.a $LIB/libspirv2air.a $LIB/libairbc.a $LIB/libmtlb.a \
  $LIB/libglslang-spirv.a $LIB/libfmt.a $LIB/libsnappy.a $LIB/libxxhash.a $LIB/libzlib-ng.a \
  $SDK/lib/librexbase.dylib $SDK/lib/librexgpu.dylib \
  -framework Foundation -framework Metal -framework MetalKit -framework MetalFX -framework QuartzCore \
  -framework AppKit -framework IOKit -framework CoreFoundation -framework CoreGraphics
echo built $G/librexgpu-xenos-metal.dylib
