#!/bin/sh
# Builds librexgpu-xenos-metal.dylib for iOS from the XeniOS graphics sources and this driver.
#   XENIOS_SOURCE   XeniOS source tree
#   XENIOS_BUILD    XeniOS iOS build tree (Ninja, Release)
#   REXGLUE_SDK     ReXGlue 0.13.1 macOS SDK            (default local/rexglue-sdk)
#   REXGLUE_SOURCE  patched ReXGlue 0.13.1 source tree, with the iOS runtime built in out/ios-arm64
#                   (default local/rexglue-source)
# The library lands in local/xenios-gpu/ios/.
set -e
D=$(cd "$(dirname "$0")" && pwd); L=$(dirname "$D")
XS=${XENIOS_SOURCE:?set XENIOS_SOURCE to the XeniOS source tree}
XB=${XENIOS_BUILD:?set XENIOS_BUILD to the XeniOS iOS build tree}
SDK=${REXGLUE_SDK:-$L/local/rexglue-sdk}; RS=${REXGLUE_SOURCE:-$L/local/rexglue-source}
G=$L/local/xenios-gpu; REX=$RS/out/ios-arm64; OBJ=$G/ios-objs; LIB=$XB/obj/iOS
mkdir -p "$OBJ" "$G/ios"
python3 $D/recompile.py $XB $D/shim $OBJ | tail -3
FLAGS=$(python3 $D/flags.py $XB xenia-gpu ucode.cc)
cd $XB
eval /usr/bin/c++ -I$D/shim $FLAGS -c $D/shim/host_shim.cc -o $OBJ/host_shim.o
eval /usr/bin/cc -x c $(echo "$FLAGS" | sed 's/-std=gnu++20//') -I$XS/third_party -c $D/shim/stb_image_write.c -o $OBJ/stb_image_write.o
for f in surface_ios metal_presenter_surface_ios; do
  eval /usr/bin/c++ -x objective-c++ -fblocks -I$D/shim $FLAGS -c $XS/src/xenia/ui/ios/game/$f.mm -o $OBJ/$f.o
done
eval /usr/bin/c++ -x objective-c++ -fblocks -I$D/shim $FLAGS -std=gnu++23 -I$RS/include -I$SDK/include -Wno-error -c $D/metal_driver.mm -o $OBJ/metal_driver.o
eval /usr/bin/c++ -x objective-c++ -fblocks $FLAGS -std=gnu++23 -I$D -I$SDK/include -Wno-error -c $D/imgui_overlay.mm -o $OBJ/imgui_overlay.o
SYSROOT=$(xcrun --sdk iphoneos --show-sdk-path)
/usr/bin/c++ -dynamiclib -arch arm64 -isysroot $SYSROOT -miphoneos-version-min=26.0 -install_name @rpath/librexgpu-xenos-metal.dylib \
  -o $G/ios/librexgpu-xenos-metal.dylib $OBJ/*.o \
  $LIB/libxenia-ui-metal.a $LIB/libxenia-ui.a $LIB/libxenia-base.a $LIB/libspirv2air.a $LIB/libairbc.a $LIB/libmtlb.a \
  $LIB/libglslang-spirv.a $LIB/libfmt.a $LIB/libsnappy.a $LIB/libxxhash.a $LIB/libzlib-ng.a \
  $REX/librexbase.dylib $REX/librexgpu.dylib \
  -framework Foundation -framework Metal -framework MetalKit -framework MetalFX -framework QuartzCore \
  -framework UIKit -framework IOKit -framework CoreFoundation -framework CoreGraphics
echo built $G/ios/librexgpu-xenos-metal.dylib
