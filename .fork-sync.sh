# Config for ~/.claude/scripts/fork-sync.sh (the fork-sync skill). Sourced by bash.
# Fork main = Muesli-HQ/muesli main + one layer per open STRML PR + the fork-local commits.
UPSTREAM_REPO="Muesli-HQ/muesli"
AUTHOR="STRML"
EXTRA_PRS=()
# Upstream PRs never get force-pushed: a conflicting PR gets upstream/main merged in.
PR_UPDATE="merge"

# Build with tests and check CI shard assignments; --test also runs the full suite.
fork_check() {
	local scratch swift_env=() metal_info metal_path metal_id direct_telemetry
	scratch="$(scripts/muesli_spm_scratch_path.sh test)"

	# Xcode 27+ ships a `metal` stub in XcodeDefault.xctoolchain that SwiftPM invokes directly,
	# failing unless EXTERNAL_TOOLCHAINS_DIR and TOOLCHAINS include the mounted MetalToolchain.
	# Scoped to swift build/test only so xcodebuild DerivedData stays warm in fork_install.
	if [[ -z "${EXTERNAL_TOOLCHAINS_DIR:-}" ]]; then
		metal_info="$(xcodebuild -showComponent MetalToolchain 2>/dev/null || true)"
		metal_path="$(printf '%s\n' "$metal_info" | sed -n 's/^Toolchain Search Path: //p' | head -n 1)"
		metal_id="$(printf '%s\n' "$metal_info" | sed -n 's/^Toolchain Identifier: //p' | head -n 1)"
		if [[ -n "$metal_path" && -d "$metal_path" && -n "$metal_id" ]]; then
			swift_env=(
				"EXTERNAL_TOOLCHAINS_DIR=$metal_path"
				"TOOLCHAINS=${TOOLCHAINS:-$metal_id com.apple.dt.toolchain.XcodeDefault}"
			)
		fi
	fi

	# Ensure upstream sync didn't introduce unguarded TelemetryDeck.signal calls outside TelemetryPrivacy.swift.
	direct_telemetry="$(git grep -n 'TelemetryDeck\.signal' -- 'native/MuesliNative/Sources/' ':!native/MuesliNative/Sources/MuesliNativeApp/TelemetryPrivacy.swift' || true)"
	if [[ -n "$direct_telemetry" ]]; then
		printf 'ERROR: direct TelemetryDeck.signal call(s) bypass fork consent gate:\n%s\n' "$direct_telemetry" >&2
		return 1
	fi

	if [[ ${#swift_env[@]} -gt 0 ]]; then
		env "${swift_env[@]}" swift build --build-tests --package-path native/MuesliNative --scratch-path "$scratch"
	else
		swift build --build-tests --package-path native/MuesliNative --scratch-path "$scratch"
	fi
	scripts/test_ci_test_shards.sh
	if has_arg --test; then
		if [[ ${#swift_env[@]} -gt 0 ]]; then
			env "${swift_env[@]}" swift test --skip-build --package-path native/MuesliNative --scratch-path "$scratch"
		else
			swift test --skip-build --package-path native/MuesliNative --scratch-path "$scratch"
		fi
	fi
	scripts/muesli_spm_gc.sh --apply || true
}

# Rebuild the daily-driver MuesliDev. dev-test-local.sh keeps the signing identity, so macOS
# permissions survive, and refuses while MuesliDev runs (quit it, then --install-only).
fork_install() {
	scripts/dev-test-local.sh || return 3
}
