#!/bin/sh
# Auto's Mac tests on the samples (docs/AUTO-PLAN.md), optimised (as tools/kit-tests.sh: a plain
# debug build runs them about 6x slower, release rebuilds 7x slower). Photos run side by side
# (AutoReference.eachPhoto).
#
#   tools/auto-tests.sh SceneRuleTests
#   tools/auto-tests.sh "AutoSheetTests.testAutoOnTheSamples|SceneRuleTests"
cd "$(dirname "$0")/../Packages/LightsmithKit" || exit 1
LIGHTSMITH_SAMPLES=1 exec swift test -Xswiftc -O --scratch-path .build/opt --filter "${1:?which tests (a --filter pattern)}"
