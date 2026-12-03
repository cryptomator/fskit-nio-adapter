#!/bin/zsh
#
# Checks the Swift sources with SwiftFormat and SwiftLint, and checks that
# smoke-test.sh parses. Fails when any of these checks reports anything.
#
# With --staged it formats and lints the staged Swift files and parses the
# index copy of smoke-test.sh, for use as a pre-commit hook. The formatting
# goes into the index and the working tree. The script then fails, so that the
# hook holds the commit back and the formatting can be reviewed.
#
# Based on https://merowing.info/posts/improve-build-times-by-extracting-3rd-party-tooling-to-processing-script/
#
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
FSKIT_DIR="${SCRIPT_DIR:h}"
REPO_ROOT="${FSKIT_DIR:h}"
FINAL_STATUS=0

# git-format-staged.py exits with 0 after it reformatted a file, so anything it prints counts as a failure as well.
process_output() {
	echo "==> Running $1"
	local output tool_status=0
	output="$("${@:2}" 2>&1)" || tool_status=$?
	if (( tool_status )) || [[ -n "$output" ]]; then
		print -r -- "$output"
		FINAL_STATUS=1
	fi
}

# A single quote in one of the single-quoted perl and awk programs of smoke-test.sh, also in a comment there, ends the program early. Only a run on a mount executes the script, so the check parses it.
# zsh -n reports the parse errors of a script on standard input without line numbers and exits with 0, so it reads /dev/stdin as a file. +o bgnice keeps it from lowering the priority of the background jobs it parses, which a sandbox refuses with a message that would fail the check.
smoke_test_parses() {
	zsh -n +o bgnice /dev/stdin 2>&1 | sed "s|^/dev/stdin:|fskit/scripts/smoke-test.sh:|" && return
	echo "error: smoke-test.sh does not parse. A single quote in a single-quoted perl or awk program, also in a comment, is a likely cause, and the line zsh reports can be far from it."
	return 1
}

if [[ "${1:-}" == "--staged" ]]; then
	# git-format-staged.py passes paths relative to the repository root
	cd "$REPO_ROOT"
	process_output "SwiftFormat" python3 fskit/scripts/git-format-staged.py -f 'swiftformat stdin --stdinpath "{}" --quiet' 'fskit/*.swift'
	# SwiftLint prints <nopath> as the path of a finding in content it reads from standard input, so sed replaces it with the file's path.
	# git-format-staged.py stops at the first file whose command fails, so the command succeeds once it has printed findings. They fail the check as output, and the remaining files are linted as well.
	process_output "SwiftLint" python3 fskit/scripts/git-format-staged.py --no-write -f '
		output="$(swiftlint --use-stdin --strict --quiet --config fskit/.swiftlint.yml 2>&1)"
		lint_status=$?
		[ -n "$output" ] || exit $lint_status
		printf "%s\n" "$output" | sed "s|^<nopath>|{}|" >&2
	' 'fskit/*.swift'
	git show :fskit/scripts/smoke-test.sh | process_output "zsh -n on smoke-test.sh" smoke_test_parses || FINAL_STATUS=1
	if (( FINAL_STATUS )); then
		echo "error: changes were made or are required, see the output above" >&2
	fi
else
	cd "$FSKIT_DIR"
	swiftformat --lint . || FINAL_STATUS=1
	swiftlint --strict --quiet . || FINAL_STATUS=1
	process_output "zsh -n on smoke-test.sh" smoke_test_parses < scripts/smoke-test.sh || FINAL_STATUS=1
fi

exit $FINAL_STATUS
