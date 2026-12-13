#!/usr/bin/env bash
# One command from a clean checkout to a notarized, verified DMG.
#
#   scripts/release.sh                        # ad-hoc build, no notarization
#   MYNAH_NOTARIZE=1 \
#   SAGE_VOICE_CODESIGN_IDENTITY="Developer ID Application: …" \
#     scripts/release.sh                      # the real thing
#
# Order matters and is not arbitrary:
#   provision before tests — the suite does not fail when a vendored tool is
#                          missing, it skips, and XCTest reports a skipped test
#                          as an executed one. Staging the tools first is what
#                          turns those skips back into assertions. Nothing in
#                          provisioning signs anything — every one of those
#                          scripts downloads or builds an input and stops — so
#                          the tests-before-signing invariant below is untouched
#                          by having moved them up.
#   tests before build   — a release that fails its own suite should never reach
#                          a signing key
#   build before package — package-app.sh copies binaries, it does not make them
#   package before dmg   — create-dmg.sh refuses an unsigned bundle
#   notarize before dmg  — the ticket staples to the .app; an image built before
#                          that carries an unstapled bundle and needs the network
#                          on first launch. Notarizing the image instead does not
#                          work at all: notarize.sh takes a bundle, not a file.
#   dmg last             — so the image is built around a stapled bundle and its
#                          .sha256 describes the bytes that actually ship
#   verify after staple  — the only check that answers "will this launch on a Mac
#                          that has never seen it"
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

NOTARIZE="${MYNAH_NOTARIZE:-0}"
SIGN_IDENTITY="${SAGE_VOICE_CODESIGN_IDENTITY:--}"
export SAGE_VOICE_CODESIGN_IDENTITY="$SIGN_IDENTITY"

step() { printf '\n=== %s\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }

# Fail before the slow part rather than after it. Notarization with an ad-hoc
# signature is rejected by Apple minutes into the submission, and the useful
# time to learn that is now.
if [[ "$NOTARIZE" == "1" || "$NOTARIZE" == "true" ]]; then
  [[ "$SIGN_IDENTITY" != "-" ]] \
    || die "MYNAH_NOTARIZE=1 needs SAGE_VOICE_CODESIGN_IDENTITY set to a Developer ID Application identity.
Apple will not notarize an ad-hoc signature."
  [[ -n "${MYNAH_NOTARY_PROFILE:-}" || -n "${MYNAH_APPLE_ID:-}" ]] \
    || die "MYNAH_NOTARIZE=1 needs MYNAH_NOTARY_PROFILE (or MYNAH_APPLE_ID + MYNAH_TEAM_ID + MYNAH_APP_PASSWORD).
See scripts/notarize.sh for how to store a keychain profile."
fi

# Everything the build and the suite consume, staged before either runs.
#
# **This block used to sit after the tests, and that is what let a release ship
# an unexercised document surface.** `DocumentExporter.locate()` looks in two
# places only — `../Resources/<tool>` inside Mynah.app, and `vendor/<tool>` in a
# checkout — and `vendor/` is gitignored. So on a clean checkout pandoc and typst
# were simply absent when the suite ran, every document test threw `XCTSkip`, and
# the gate below counted them as executed. Measured on this checkout on
# 2026-08-04 by holding vendor/pandoc aside and running the whole suite:
#
#   pandoc staged   Executed 1815 tests, with 21 tests skipped
#   pandoc absent   Executed 1815 tests, with 33 tests skipped
#
# Both runs passed. The executed count does not move by one, twelve document
# tests are the entire difference, and the check this step used to make —
# `grep -qE "Executed [1-9][0-9]* tests"` — went green on the second one.
#
# Nothing below signs, packages or notarizes anything: each script downloads or
# builds an input, verifies its SHA-256, and stops. So moving them in front of
# the tests costs the ordering invariant nothing — the suite still runs before
# `swift build`, and a failing suite still never reaches the signing key.
#
# The scripts all stop early when their output is already staged, so on a repeat
# run in a working repo this block is close to free. On a genuinely clean
# checkout it is the slowest part of the release, mostly because espeak-ng is
# built from source rather than downloaded.
# The brain, first, because this is the cheapest possible place to fail.
#
# **This step did not exist, and Mynah 2.0.0 shipped SAGE 11.17.15 because of
# it.** Vendoring was a manual instruction in docs/RELEASE.md, so the release
# packaged whatever happened to be sitting in vendor/ — on this checkout, a copy
# staged five SAGE releases earlier. Nothing printed a version, so nothing ever
# contradicted it, and the beta line plus 2.0.0 all went out on it.
#
# vendor-sage.sh already had the guard: it compares the staged bundle against
# SAGE_RELEASE_TAG and exits 1 naming the exact command to fix it. That check was
# skipped entirely while the tag defaulted to `latest`, which is a version nobody
# can be compared against. With the tag pinned it is live, and calling the script
# from here is what turns "whatever is in vendor/" back into "the pinned version,
# or a hard stop".
#
# It is first in the block, not merely somewhere in it, because a mismatch should
# cost seconds rather than being discovered after espeak-ng has been built from
# source. The script keeps a matching staged copy rather than re-fetching, so the
# common case is close to free.
step "vendor the SAGE brain"
bash scripts/vendor-sage.sh

step "provision signed speech assets"
bash scripts/provision-asr-assets.sh

step "provision signed Signal helper"
bash scripts/provision-signal-cli.sh

# The native voice's two binaries. package-app.sh requires both and this script
# would otherwise never produce them — the same omission the call endpoint below
# documents, which stayed hidden for several releases because the working repo
# happened to have the artifact lying around from a manual run.
#
# ONNX Runtime has to be staged before the first SwiftPM command of the run and
# not merely before packaging, because Package.swift decides whether the
# KokoroEngine and KokoroEngineTests targets exist at all by looking for
# `vendor/onnxruntime/lib/libonnxruntime.dylib` while the manifest is being
# evaluated. Provision it afterwards and SwiftPM serves the manifest it already
# cached, the whole Kokoro test target stays out of the graph, and the suite
# reports a healthy number having never built it. Confirmed here: staging the
# dylib into an already-evaluated tree left `swift package describe` listing
# five targets, and the Kokoro three only came back after the cache was bypassed.
step "provision ONNX Runtime for the native voice"
bash scripts/provision-onnxruntime.sh

step "provision espeak-ng for the native voice"
bash scripts/provision-espeak-ng.sh

# The document writers, and the one package a drawn diagram needs.
#
# provision-typst-packages.sh was never called from here at all, which
# package-app.sh:474 turns into a hard stop on a clean checkout — "Required
# Typst packages are missing" — after the tests, the build and the notarization
# have already been paid for. It is also what four of the skips above were
# waiting on.
step "provision pandoc and typst for documents"
bash scripts/provision-pandoc.sh
bash scripts/provision-typst.sh
bash scripts/provision-typst-packages.sh

# WhatsApp: the Node runtime, and the Baileys bridge that runs on it.
#
# Before the tests rather than after, for the same reason the document writers
# moved up in the CI workflow: provision-whatsapp-bridge.sh runs the bridge's
# own 45 tests and refuses a tree that cannot ship — a native addon appearing
# in the dependency graph, or a bridge that installs but does not start. Those
# are answers worth having before an hour of building and notarising, not after.
#
# Not gated on SAGE_VOICE_REQUIRE_WHATSAPP. A release should always try to
# carry WhatsApp; the flag in package-app.sh decides whether *missing* it is
# fatal, and that is a different question from whether to attempt it.
step "provision node and the WhatsApp bridge"
bash scripts/provision-node.sh
bash scripts/provision-whatsapp-bridge.sh

step "tests"
# Two things, and the second is the one that matters.
#
# `swift test` on its own does not run the suite on an Apple Silicon Mac where
# the xctest runner resolves to x86_64: the arm64 test bundle fails to load with
# "incompatible architecture", the swift-testing runner then reports
# "Test run with 0 tests in 0 suites passed", and the whole command **exits 0**.
# Measured here, not theorised — 1148 tests became 0 and the step went green.
# `arch -arm64` is what actually runs them; `--arch arm64` does not, because it
# changes what is built rather than what loads it.
#
# And then the assertion, because the arch fix only addresses the cause known
# today. A gate that silently runs zero tests is worse than no gate: this script
# puts tests before the build precisely so a failing suite never reaches a
# signing key, and a step that passes without executing anything hands that key
# over while looking like it did its job. So the run is measured rather than the
# exit code trusted.
#
# The measurement lives in scripts/assert-test-run.sh because the release
# workflow has to make exactly the same one — it used to run a bare `swift test`
# with no check at all, which is how no document test has ever run on a public
# runner. Two scripts agreeing about the numbers by copy is two scripts waiting
# to disagree.
# **The live-node tests, which had never run on a release.**
#
# Four tests talk to the SAGE on this Mac, and they are the only ones that can
# see the failure that cost 1.7.5 four separate fixes: code reading a shape the
# node stopped emitting. A stub cannot catch that — a fixture agrees with
# whatever the code expects, by construction — so these are the whole defence.
#
# They were gated behind an environment variable set nowhere in this repository,
# under two different names, and a skipped test counts as a pass. So the defence
# written for the exact defect family this project keeps hitting was skipped in
# every build that has ever shipped. See Tests/SageVoiceCoreTests/LiveNode.swift.
#
# Turned on only when there is a node to talk to, because the alternative is a
# release that cannot be cut on a machine without SAGE installed. Which one
# happened is printed rather than left to be deduced from a skip count — a
# silent "off" here is how this went unnoticed for five releases.
SAGE_FOR_TESTS="${MYNAH_SAGE_APP:-/Applications/SAGE.app/Contents/MacOS/sage-gui}"
if [[ -x "$SAGE_FOR_TESTS" ]]; then
  export MYNAH_LIVE_NODE_TESTS=1
  echo "      live-node tests: ON ($SAGE_FOR_TESTS)"
else
  echo "      live-node tests: OFF — no SAGE at $SAGE_FOR_TESTS, so the four tests that"
  echo "      read the real node will skip. Set MYNAH_SAGE_APP to run them."
fi

TEST_LOG="$(mktemp "${TMPDIR:-/tmp}/mynah-release-tests.XXXXXX")"
trap 'rm -f "$TEST_LOG"' EXIT
# `uname -m` reports x86_64 when this script was launched from a Rosetta shell,
# even on the Apple-silicon release Mac. Testing the architecture we can launch
# answers the real question and avoids building an arm64 bundle only to ask an
# x86_64 XCTest runner to load it.
if /usr/bin/arch -arm64 /usr/bin/true 2>/dev/null; then
  arch -arm64 swift test 2>&1 | tee "$TEST_LOG"
else
  swift test 2>&1 | tee "$TEST_LOG"
fi
bash scripts/assert-test-run.sh "$TEST_LOG"

step "release build"
swift build -c release --arch arm64

# The call endpoint, which package-app.sh requires and this script never built.
#
# It went unnoticed because every release so far was cut from the working repo,
# where `.build/sage-voice-webrtc` was left behind by an earlier manual run.
# Building from a clean checkout is what surfaced it: package-app.sh stops with
# "Required call endpoint is missing", naming the file and not the reason this
# script did not produce it.
#
# Separate from `swift build` because the endpoint is Go with cgo and a static
# libopus, so it is built one architecture at a time — see the trap documented
# in the script itself, where a Rosetta Go toolchain silently emits an Intel
# binary that cannot link an arm64 archive.
step "call endpoint"
bash webrtc/scripts/build-endpoint.sh

step "package + sign"
bash scripts/package-app.sh

step "verify bundled speech recognition on an isolated port"
python3 scripts/smoke-bundled-asr.py "${SAGE_VOICE_APP_PATH:-$ROOT/dist/Mynah.app}"

# Notarize BEFORE the disk image, not after.
#
# This used to run create-dmg.sh first and then hand the .dmg to notarize.sh,
# which fails outright: notarize.sh guards with `[[ -d "$APP" ]]` and a disk
# image is a file, so every notarized run died on "No app at …/Mynah.dmg". The
# one-command path in this script's own header had therefore never once
# produced a notarized release; every real one was assembled by hand.
#
# Two more things went wrong in that order even after the argument was right:
#
#   * Stapling the app does not staple a disk image built before it, so the
#     image shipped an unstapled bundle and first launch needed the network —
#     the exact thing the old comment here claimed to be preventing.
#   * create-dmg.sh writes the .sha256 as it builds. Attaching a ticket
#     afterwards rewrites the image, so the recorded checksum described a file
#     that no longer existed and verify-dmg.sh failed on its first check.
#
# Notarizing the bundle first settles all three: the ticket is stapled to the
# app, the image is then built around an already-stapled bundle, and the
# checksum is written last, over the bytes that actually ship.
if [[ "$NOTARIZE" == "1" || "$NOTARIZE" == "true" ]]; then
  step "notarize + staple"
  bash scripts/notarize.sh "$ROOT/dist/Mynah.app"
fi

step "disk image"
DMG="$(bash scripts/create-dmg.sh | head -1)"
[[ -f "$DMG" ]] || die "create-dmg.sh did not produce an image"

step "verify"
if ! bash scripts/verify-dmg.sh "$DMG"; then
  if [[ "$NOTARIZE" == "1" || "$NOTARIZE" == "true" ]]; then
    die "a notarized release failed verification — do not publish this"
  fi
  echo
  echo "note: Gatekeeper/staple checks fail for an ad-hoc build. Expected."
  echo "      Set MYNAH_NOTARIZE=1 with a Developer ID identity for a real release."
fi

echo
echo "Artifact:"
ls -lh "$DMG" "$DMG.sha256"
