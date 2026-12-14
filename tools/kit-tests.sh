#!/bin/sh
# LightsmithKit's tests in an optimised debug build: about as fast to run as release (the full suite
# in about 1 min, against 6.5 in a plain debug build; the bake tests 8 s against 166), and about as
# fast to rebuild as debug after a change (8 s, against 58 in release). Its own build folder
# (.build/opt), so it doesn't rebuild what `swift build` or Xcode made. Extra arguments go to
# `swift test`.
#
#   tools/kit-tests.sh BakedMasksTests
#   tools/kit-tests.sh "SubjectMattingTests|PhotoMeasurementsTests"
#   tools/kit-tests.sh            (every test: when a change touches much)
cd "$(dirname "$0")/../Packages/LightsmithKit" || exit 1
if [ -n "$1" ]; then filter="$1"; shift; exec swift test -Xswiftc -O --scratch-path .build/opt --filter "$filter" "$@"; fi
exec swift test -Xswiftc -O --scratch-path .build/opt
