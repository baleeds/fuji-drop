#!/bin/sh
# Auto's Mac tests on the samples (docs/AUTO-PLAN.md), optimised: a debug build runs them about
# 6x slower. Photos run side by side (AutoReference.eachPhoto).
#
#   tools/auto-tests.sh SceneRuleTests
#   tools/auto-tests.sh "AutoSheetTests.testAutoOnTheSamples|SceneRuleTests"
cd "$(dirname "$0")/../Packages/FujiDropKit" || exit 1
FUJIDROP_SAMPLES=1 exec swift test -c release -Xswiftc -enable-testing --filter "${1:?which tests (a --filter pattern)}"
