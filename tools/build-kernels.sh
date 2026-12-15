#!/bin/zsh
# Compiles every Core Image kernel (MetalKernels.allSources) into a Metal library of its own, for
# macOS and iOS, into LightsmithKit's Resources/Kernels. Run after changing a kernel's source;
# KernelLibraryTests fails until then (the app compiles a changed source at run time meanwhile).
# Needs the Metal Toolchain: xcodebuild -downloadComponent MetalToolchain
set -euo pipefail
root=${0:A:h:h}
pkg=$root/Packages/LightsmithKit
out=$pkg/Sources/LightsmithKit/Resources/Kernels
dump=$(mktemp -d)
trap 'rm -rf "$dump"' EXIT

(cd "$pkg" && LIGHTSMITH_KERNEL_DUMP=$dump swift test --filter KernelLibraryTests/testDumpSources >/dev/null)
rm -f "$out"/macos/*.metallib(N) "$out"/ios/*.metallib(N)
# Links a kernel on its own; one that samples (`coreimage::sampler`) needs Core Image's library
# too. Only those link with it, so the others build as before.
link() {
  xcrun -sdk $1 metallib "$2" -o "$3" 2>/dev/null || xcrun -sdk $1 metal "$2" -o "$3" -framework CoreImage
}
count=0
for src in "$dump"/*.metal; do
  key=${src:t:r}
  for name in ${(f)"$(<"$dump/$key.names")"}; do
    # A function of its own makes each kernel's library different (MetalKernels: one library per kernel).
    one=$dump/$key.$name.metal
    { cat "$src"; print "\n[[stitchable]] float4 lightsmithLibrary_$name(coreimage::sample_t px) { return px; }"; } > "$one"
    xcrun -sdk macosx metal -c "$one" -o "$dump/mac.air" -mmacosx-version-min=15.0
    link macosx "$dump/mac.air" "$out/macos/$key.$name.metallib"
    xcrun -sdk iphoneos metal -c "$one" -o "$dump/ios.air" -mios-version-min=26.0
    link iphoneos "$dump/ios.air" "$out/ios/$key.$name.metallib"
    count=$((count + 1))
  done
done
print "$count kernels built into $out"
