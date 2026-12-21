#!/bin/zsh
#
# Exercises mounted volumes: starts SmokeMountMain, which mounts and unmounts
# directories and a throwaway vault on command, works on each volume through
# the shell, and scans the JVM's log for failures the shell did not see.
#
# Needs macOS 27 and the test host app installed at
# /Applications/FSKitNioHost.app with its extension enabled, see the README.
# The volumes get the file system type that extension declares, and the
# extension process that serves the first mount has to come from that app.
#
# Usage: smoke-test.sh [--stop-on-failure] [scenario ...]
#
#   --stop-on-failure  stop at the first failed check and leave the volumes as
#                      they are until return is pressed. Needs a terminal.
#   scenario           run only the named scenarios instead of all of them
#
# Scenarios:
#   basics io listing modes renames names links unreadable-directory
#   open-unlinked backend-failure parallel two-mounts occupied external-unmount
#   busy-unmount read-only outside conflict failclose vault
#   access, which joins them only where SMOKE_OTHER_ACCOUNT is set
#
# Environment:
#   SMOKE_OTHER_ACCOUNT  a second account, not root. The scenario access works
#                        on a volume as that account, which `sudo -n -u` has
#                        to reach without a password.
#   SMOKE_NATIVE_LIBRARY a built libFSKitNioSupport.dylib, which reports changes
#                        made outside a volume. Without it the build makes the
#                        library, which needs the Swift toolchain.
#
# Exit status: 0 if every check passed, 1 if checks failed, 2 if the test could
# not run, 129, 130 or 143 if a signal ended it.
#
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
FSKIT_DIR="${SCRIPT_DIR:h}"
REPO_ROOT="${FSKIT_DIR:h}"
INSTALLED_APPEX=/Applications/FSKitNioHost.app/Contents/Extensions/FSKitNioExtension.appex
# relative to the appex
EXTENSION_EXECUTABLE=Contents/MacOS/FSKitNioExtension
SCENARIOS=(basics io listing modes renames names links unreadable-directory open-unlinked backend-failure parallel two-mounts occupied external-unmount busy-unmount read-only outside conflict failclose vault)
# access needs a second account and joins the others only where SMOKE_OTHER_ACCOUNT names one
OPT_IN_SCENARIOS=(access)
# macOS drops the names it cached in a directory on request from 27.2.1 on
autoload -Uz is-at-least
is-at-least 27.2.1 "$(sw_vers -productVersion)" && DIRECTORY_PURGE=1 || DIRECTORY_PURGE=0
# and those it cached in the volume's root from 27.3 on
is-at-least 27.3 "$(sw_vers -productVersion)" && ROOT_PURGE=1 || ROOT_PURGE=0

usage() {
	echo "usage: smoke-test.sh [--stop-on-failure] [scenario ...]" >&2
	echo "scenarios: $SCENARIOS" >&2
	echo "with SMOKE_OTHER_ACCOUNT: $OPT_IN_SCENARIOS" >&2
	exit 2
}

STOP_ON_FAILURE=0
typeset -aU SELECTED
for argument in "$@"; do
	if [[ "$argument" == --stop-on-failure ]]; then
		STOP_ON_FAILURE=1
	elif (( ${SCENARIOS[(Ie)$argument]} || ${OPT_IN_SCENARIOS[(Ie)$argument]} )); then
		SELECTED+=("$argument")
	else
		usage
	fi
done
if (( STOP_ON_FAILURE )) && [[ ! -t 0 ]]; then
	echo "error: --stop-on-failure needs a terminal on standard input" >&2
	usage
fi
if (( ${#SELECTED} == 0 )); then
	SELECTED=($SCENARIOS)
	if [[ -n "${SMOKE_OTHER_ACCOUNT:-}" ]]; then
		SELECTED+=($OPT_IN_SCENARIOS)
	fi
fi
if (( ${SELECTED[(Ie)access]} )); then
	OTHER_UID="$(sudo -n -u "${SMOKE_OTHER_ACCOUNT:-}" id -u 2> /dev/null)" || OTHER_UID=""
	if [[ -z "$OTHER_UID" || "$OTHER_UID" == 0 || "$OTHER_UID" == "$UID" ]]; then
		echo "error: the scenario access needs SMOKE_OTHER_ACCOUNT to name a second account, not root, that sudo -n -u reaches without a password" >&2
		exit 2
	fi
fi
if ! FS_TYPE_NAME="$(/usr/libexec/PlistBuddy -c "Print :EXAppExtensionAttributes:FSShortName" "$INSTALLED_APPEX/Contents/Info.plist" 2> /dev/null)"; then
	echo "error: the test host app must be installed at ${INSTALLED_APPEX:h:h:h}, see the README" >&2
	exit 2
fi

# the provider reports changes made outside a volume only with the native library, which it loads from its package
LIBRARY_RESOURCE="$REPO_ROOT/target/classes/org/cryptomator/frontend/fskit/mount/libFSKitNioSupport.dylib"
if [[ -n "${SMOKE_NATIVE_LIBRARY:-}" ]]; then
	mkdir -p "${LIBRARY_RESOURCE:h}" && cp "$SMOKE_NATIVE_LIBRARY" "$LIBRARY_RESOURCE" || exit 2
	NATIVE_PROFILE=-P'!fskit-native'
elif xcode-select -p > /dev/null 2>&1; then
	NATIVE_PROFILE=-Pfskit-native
else
	echo "error: the native library is needed: set SMOKE_NATIVE_LIBRARY to a built libFSKitNioSupport.dylib, or install the Swift toolchain" >&2
	exit 2
fi

PROGRAM_PID=""
integer CHECKS=0
typeset -a FAILED
# the offset in the program's log at which its last reply ends. Replies and the log lines of the sessions share one stream, so whatever the JVM logged before it answered a command lies before that reply.
integer REPLY_END=0
integer FIRST_MOUNT=1
typeset -A RENDEZVOUS_DIRS
# the offset up to which the log is scanned
integer LOG_CURSOR=0
integer WINDOW_START=0
# pairs of offsets between which the script unmounted one volume
typeset -a WINDOWS
# parts of log lines the current scenario expects, separated by "|": a warning or an error, and a failure the fs package reports. The scan accepts a line that holds one of them and reports the scenario if any of them appears in no line.
EXPECTED_WARNING=""
EXPECTED_FAILURE=""
typeset -a BACKGROUND_PIDS
integer CLEANED_UP=0

# --- checks ---

pass() {
	CHECKS+=1
	print -r -- "  pass  $1"
}

# fail <description> [<detail>]
fail() {
	CHECKS+=1
	FAILED+=("$SCENARIO: $1")
	print -r -- "  FAIL  $1"
	if [[ -n "${2:-}" ]]; then
		print -r -- "$2" | sed 's/^/        /'
	fi
	if (( STOP_ON_FAILURE )); then
		echo "==> Stopped. Mounted volumes:"
		own_mount_points | sed 's/^/  /'
		echo "Log: $PROGRAM_LOG"
		echo "Press return to clean up."
		read -r
		finish
	fi
}

# check <description> <command> [<argument> ...]: passes if the command succeeds. The command runs in a subshell.
check() {
	local description="$1" output
	shift
	if output="$("$@" 2>&1)"; then
		pass "$description"
	else
		fail "$description" "$output"
	fi
}

# check_fails <description> <part of the error output> <command> [<argument> ...]: passes if the command fails with that output
check_fails() {
	local description="$1" expected="$2" output
	shift 2
	if output="$("$@" 2>&1)"; then
		fail "$description" "succeeded"
	elif [[ "$output" != *"$expected"* ]]; then
		fail "$description" "$output"
	else
		pass "$description"
	fi
}

# check_lines <command> [<argument> ...]: records one check per line the command prints. A line "ok <description>" passes, any other fails.
check_lines() {
	local line output
	output="$("$@" 2>&1)"
	for line in "${(@f)output}"; do
		if [[ "$line" == "ok "* ]]; then
			pass "${line#ok }"
		else
			fail "${line#not ok }"
		fi
	done
}

# the cleanup follows from the EXIT trap
finish() {
	integer exit_status=$(( ${#FAILED} > 0 ))
	echo "==> $CHECKS checks, ${#FAILED} failed, exit status $exit_status"
	if (( exit_status )); then
		print -r -- "  ${(pj:\n  :)FAILED}"
	fi
	exit $exit_status
}

abort_run() {
	fail "$1"
	finish
}

# --- the program ---

program_alive() {
	[[ -n "$PROGRAM_PID" ]] && kill -0 "$PROGRAM_PID" 2> /dev/null
}

# Waits up to 60 s for the program to exit.
await_exit() {
	local attempt
	for attempt in {1..300}; do
		program_alive || return 0
		sleep 0.2
	done
	return 1
}

# Prints a process and its descendants.
process_tree() {
	local child
	print -r -- "$1"
	for child in $(pgrep -P "$1"); do
		process_tree "$child"
	done
}

# await_reply <timeout in seconds>: waits for the reply that follows the last one and leaves it in REPLY_MARKER and REPLY_MESSAGE. Fails if none arrives in time or the program is gone.
await_reply() {
	local found REPLY_ID
	integer polls=$(( $1 * 5 )) alive length
	while true; do
		# looked up first: once the program is gone, its last reply is in the log
		program_alive && alive=1 || alive=0
		# a last line that is still incomplete is left for the next look
		found="$(tail -c +$(( REPLY_END + 1 )) "$PROGRAM_LOG" | /usr/bin/perl -n /dev/fd/4 4<<'PERL'
BEGIN { binmode(STDIN); binmode(STDOUT) }
next if $found || !/\n\z/;
$length += length;
if (/SmokeMountMain - REPLY (.*)/) { $found = 1; print "$length $1\n" }
PERL
		)"
		if [[ -n "$found" ]]; then
			read -r length REPLY_MARKER REPLY_ID REPLY_MESSAGE <<< "$found"
			REPLY_END+=$length
			return 0
		fi
		(( alive && polls-- > 0 )) || return 1
		sleep 0.2
	done
}

# the seconds the program is given to answer a command. Each lies above what the provider takes at worst. For quit, that holds as long as no volume is left for the program to unmount.
typeset -A TIMEOUTS=(mount 90 unmount 45 unmount-forced 45 sync 10 quit 60)

# request <command> [<field> ...]: sends a command to the program and waits for its reply
request() {
	program_alive || abort_run "the program is running"
	print -u3 -r -- "${(pj:\t:)@}" 2> /dev/null || abort_run "the program takes commands"
	await_reply "$TIMEOUTS[$1]" || abort_run "the program answers $1 within $TIMEOUTS[$1] s"
}

# reply_is <marker> [<part of the message>]
reply_is() {
	if [[ "$REPLY_MARKER" != "$1" || "$REPLY_MESSAGE" != *"${2:-}"* ]]; then
		print -r -- "the program replied $REPLY_MARKER $REPLY_MESSAGE"
		return 1
	fi
}

# --- the mount table ---

# Prints "<source> on <mount point>" for every volume of the type FS_TYPE_NAME, split off a line of the mount table as MountTable.sourcesOfMountsAt does.
fs_type_mounts() {
	local line
	/sbin/mount | while IFS= read -r line; do
		if [[ "${line##* \(}" == "$FS_TYPE_NAME",* ]]; then
			print -r -- "${line% \(*}"
		fi
	done
}

# Prints the source of the volume of the type FS_TYPE_NAME mounted at a mount point, if there is one.
mounted_source() {
	local mount entry="on ${1:A}"
	fs_type_mounts | while IFS= read -r mount; do
		if [[ "$mount" == *" $entry" ]]; then
			print -r -- "${mount% $entry}"
		fi
	done
}

# Prints the name of the volume mounted at a mount point, as NSURLVolumeNameKey reports it.
volume_name() {
	osascript -l JavaScript -e 'ObjC.import("Foundation"); function run(argv) { const name = Ref(); $.NSURL.fileURLWithPath(argv[0]).getResourceValueForKeyError(name, $.NSURLVolumeNameKey, null); return ObjC.unwrap(name[0]); }' "$1"
}

# Prints the options the mount table lists for whatever is mounted at a mount point.
mount_options() {
	local line
	/sbin/mount | while IFS= read -r line; do
		if [[ "${line% \(*}" == *" on ${1:A}" ]]; then
			print -r -- "${line##* \(}"
		fi
	done
}

# Prints the mount points of the volumes of the type FS_TYPE_NAME inside the work directory. The work directory is new for each run, so these are this run's volumes. A path with ".." in it does not count, so that no line of the mount table can lead the cleanup out of the work directory.
own_mount_points() {
	local mount mount_point
	fs_type_mounts | while IFS= read -r mount; do
		mount_point="${mount#* on }"
		if [[ "$mount_point" == "${WORK_DIR:A}/"* && "$mount_point" == "${mount_point:a}" ]]; then
			print -r -- "$mount_point"
		fi
	done
}

# --- mounting and unmounting ---

# Prints the PIDs of the extension processes, whichever app they come from. Each mount gets a process of its own.
extension_pids() {
	pgrep -f "${INSTALLED_APPEX:t}/$EXTENSION_EXECUTABLE" || true
}

# require_installed_extension [<PID> ...]: ends the script unless the extension processes that are not among the given PIDs all run from the installed test host app. Another copy of an extension that declares the same file system type, in another app or at another path, can serve the mounts instead.
require_installed_extension() {
	local pid executable
	local -a pids_before=("$@") pids_after new_pids
	# a mount can start more than one process
	local -aU served_by
	pids_after=($(extension_pids))
	new_pids=(${pids_after:|pids_before})
	if (( ${#new_pids} == 0 )); then
		echo "error: the first mount started no extension process" >&2
		exit 2
	fi
	for pid in $new_pids; do
		executable="$(ps -o comm= -p "$pid")"
		if [[ "$executable" != "$INSTALLED_APPEX/$EXTENSION_EXECUTABLE" ]]; then
			served_by+=("${executable:-process $pid}")
		fi
	done
	if (( ${#served_by} )); then
		echo "error: the first mount was served by ${(j:, :)served_by}, not by $INSTALLED_APPEX/$EXTENSION_EXECUTABLE" >&2
		exit 2
	fi
}

# mount_volume <id> <plain|vault> <rw|ro> <backing directory> <mount point> [nosource|failclose]: fails, having recorded the failure, unless the mount table confirms the volume. With nosource, the volume's server has no source of changes made outside it. With failclose it has none either, and fails the close of the first channel it opens on a file whose name starts with failclose, after closing the channel. After a failure, nothing may be written to the mount point.
mount_volume() {
	local id="$1" mount_point="$5" source
	local -a pids_before
	mkdir -p "$mount_point"
	if (( FIRST_MOUNT )); then
		pids_before=($(extension_pids))
	fi
	request mount "$@"
	if [[ "$REPLY_MARKER" != MOUNTED ]]; then
		if (( FIRST_MOUNT )) && [[ "$REPLY_MESSAGE" == *"Unable to invoke task"* || "$REPLY_MESSAGE" == *"is disabled"* ]]; then
			echo "error: the extension of the test host app, which declares the file system type $FS_TYPE_NAME, must be registered and enabled, see the README: $REPLY_MESSAGE" >&2
			exit 2
		fi
		fail "$id is mounted" "$REPLY_MESSAGE"
		return 1
	fi
	if (( FIRST_MOUNT )); then
		require_installed_extension $pids_before
	fi
	FIRST_MOUNT=0
	source="$(mounted_source "$mount_point")"
	if [[ -z "$source" ]]; then
		fail "$id is mounted" "the mount table does not list $mount_point"
		return 1
	fi
	RENDEZVOUS_DIRS[$id]="${${source#file://}%/}"
	if [[ ! -d "${RENDEZVOUS_DIRS[$id]}" ]]; then
		fail "$id is mounted" "the mount table names the source $source, which is no manifest directory"
		return 1
	fi
	pass "$id is mounted"
}

is_empty_directory() {
	[[ -d "$1" && ! -L "$1" && -z "$(ls -A "$1")" ]]
}

# check_unmounted <id> <mount point>: confirms that nothing is left of a volume
check_unmounted() {
	check "$1 is gone from the mount table" test -z "$(mounted_source "$2")"
	check "the manifest directory of $1 is deleted" test ! -e "${RENDEZVOUS_DIRS[$1]}"
	check "the mount point of $1 is an empty directory" is_empty_directory "$2"
}

# An unmount window is the part of the log in which the script unmounts one volume. It starts at a reply of its own, so that a session that ended earlier lies outside it. It ends with the reply to the last unmount command. Sessions are not told apart by volume, so the one session that ends in a window is taken for the unmounted volume's.
open_window() {
	request sync "$SCENARIO"
	WINDOW_START=$REPLY_END
}

close_window() {
	WINDOWS+=($WINDOW_START $REPLY_END)
}

# unmount_volume <id> <mount point>: if the unmount fails, records the failure and unmounts by force, so that the run can go on
unmount_volume() {
	local id="$1" mount_point="$2"
	open_window
	request unmount "$id"
	if [[ "$REPLY_MARKER" == UNMOUNTED ]]; then
		close_window
		pass "$id is unmounted"
		check_unmounted "$id" "$mount_point"
	else
		fail "$id is unmounted" "$REPLY_MESSAGE"
		request unmount-forced "$id"
		close_window
	fi
}

# --- the log ---

# scan_log <offset>: fails the scenario if the log reports a defect between the cursor and that offset, which becomes the cursor
scan_log() {
	local problems
	problems="$(tail -c +$(( LOG_CURSOR + 1 )) "$PROGRAM_LOG" | EXPECTED_WARNING="$EXPECTED_WARNING" EXPECTED_FAILURE="$EXPECTED_FAILURE" LC_ALL=C awk -v offset="$LOG_CURSOR" -v to="$1" -v windows="$WINDOWS" -f /dev/fd/4 4<<'AWK'
# declared(<variable>): whether the line holds one of the texts, separated by "|", that a scenario declared in that variable
function declared(name,    texts, count, i) {
	count = ENVIRON[name] == "" ? 0 : split(ENVIRON[name], texts, "|")
	for (i = 1; i <= count; i++) {
		if (index($0, texts[i])) {
			seen[name, texts[i]]++
			return 1
		}
	}
	return 0
}
function missing(name, kind,    texts, count, i) {
	count = ENVIRON[name] == "" ? 0 : split(ENVIRON[name], texts, "|")
	for (i = 1; i <= count; i++) {
		if (!seen[name, texts[i]]) {
			print "the expected " kind " is missing: " texts[i]
		}
	}
}
BEGIN { count = split(windows, bounds, " ") }
{ start = offset; offset += length($0) + 1 }
start >= to { next }
# every line of the fs package is a failure it reported for an operation
/^[0-9:.]+ \[[^]]*\] [A-Z]+ org\.cryptomator\.frontend\.fskit\.fs\./ && !declared("EXPECTED_FAILURE") { print "the fs package reported a failure: " $0 }
/^[0-9:.]+ \[[^]]*\] (WARN|ERROR) / && !declared("EXPECTED_WARNING") { print "unexpected: " $0 }
/ org\.cryptomator\.frontend\.fskit\.BridgeSession - Session ended/ {
	window = 0
	for (i = 1; i < count; i += 2) {
		if (start >= bounds[i] && start < bounds[i + 1]) {
			window = i
		}
	}
	if (!window) {
		print "a session ended outside an unmount: " $0
	} else if (++ended[window] > 1) {
		print "a second session ended during one unmount: " $0
	}
}
# a clean scan must contain one session end per unmount, and every warning and failure a scenario declared. Over a run of all scenarios, that shows that the three rules still match the log.
END {
	for (i = 1; i < count; i += 2) {
		if (!ended[i]) {
			print "no session ended during an unmount"
		}
	}
	missing("EXPECTED_WARNING", "warning")
	missing("EXPECTED_FAILURE", "failure")
}
AWK
	)" || problems="the log could not be scanned"
	LOG_CURSOR=$1
	WINDOWS=()
	EXPECTED_WARNING=""
	EXPECTED_FAILURE=""
	if [[ -z "$problems" ]]; then
		pass "the log reports no unexpected failure"
	else
		fail "the log reports no unexpected failure" "$problems"
	fi
}

# logged_in_window <text>: waits up to 10 s for a line of the log that holds the text and was written since the window opened
logged_in_window() {
	local attempt
	for attempt in {1..50}; do
		[[ "$(tail -c +$(( WINDOW_START + 1 )) "$PROGRAM_LOG" | grep -c -F -- "$1")" -gt 0 ]] && return 0
		sleep 0.2
	done
	print -r -- "no line of the log holds: $1"
	return 1
}

# --- helpers of the scenarios ---

# Prints the names in a directory, without the entry macOS adds to a volume.
entries() {
	ls -A "$1" | grep -v -E '^\.Trashes$'
}

# Fails if the directory or anything below it holds an AppleDouble companion file, or if find cannot read a directory. .Trashes is left out, since macOS creates it unreadable.
no_companion_files() {
	local found
	found="$(find "$1" -name .Trashes -prune -o -name '._*' -print)" || return 1
	[[ -z "$found" ]]
}

as_other() {
	sudo -n -u "$SMOKE_OTHER_ACCOUNT" "$@"
}

# $READ_LINK <link>: prints a link's target or fails with the error's message. /usr/bin/readlink fails without one. A command and no function, so that the other account can run it.
READ_LINK=(/usr/bin/perl -e 'defined(my $target = readlink($ARGV[0])) or die "readlink: $!\n"; print "$target\n"')

# holding_open <file> <command> [<argument> ...]: runs the command while the script holds the file open for reading. sudo closes the descriptor for what it starts, so the other account has to open the file itself.
holding_open() {
	local file="$1"
	shift
	"$@" 9< "$file"
}

checksum() {
	shasum -a 256 | cut -d ' ' -f 1
}

echo_to() {
	echo "$1" > "$2"
}

append_to() {
	echo "$1" >> "$2"
}

# forgotten_within <node id> <log offset> <seconds> [alone]: the program's log shows a FORGET of the node after the offset within that time. With alone, no request of the node may have been answered with ESTALE or ENOENT before it, since either makes the extension revoke the item as well. The offset keeps out earlier sessions, whose node ids repeat.
forgotten_within() {
	local seen attempt
	for attempt in {1..$(( $3 * 10 ))}; do
		seen="$(tail -c +$(( $2 + 1 )) "$PROGRAM_LOG" | LC_ALL=C awk -v node="[nodeId=$1," -v alone="${4:-}" -f /dev/fd/4 4<<'AWK'
!index($0, "BridgeSession - ") || !index($0, node) { next }
index($0, "ForgetRequest" node) { print "forgotten"; exit }
alone != "" && /-> Failure\[status=(2|70)\]/ { print "refused before the forget: " $0; exit }
AWK
		)" || return 1
		if [[ "$seen" == forgotten ]]; then
			return 0
		elif [[ -n "$seen" ]]; then
			print -r -- "$seen"
			return 1
		fi
		sleep 0.1
	done
	print -r -- "no FORGET of node $1 within $3 s"
	return 1
}

# open_only <read|append> <file>: opens the file and closes it without reading or writing. Fails with the open's error.
open_only() {
	/usr/bin/perl -e 'use Fcntl; my $flags = $ARGV[0] eq "append" ? O_WRONLY | O_APPEND : O_RDONLY; sysopen(my $file, $ARGV[1], $flags) or die "open: $!\n"; close($file) or die "close: $!\n"' "$1" "$2"
}

# Prints the space df reports as available at a mount point, in KiB, or nothing if df fails.
available_kb() {
	df -k "$1" 2> /dev/null | awk 'NR == 2 { print $4 }'
}

# shows_space_of <mount point> <backing directory>: df reports the same available space for both, to within 4 MiB. Right after a larger write, that shows the volume no longer reports the space from before the write, whatever else takes or frees space on the disk during the run.
shows_space_of() {
	local mounted="$(available_kb "$1")" backing="$(available_kb "$2")"
	if [[ -z "$mounted" || -z "$backing" ]] || (( mounted - backing > 4096 || backing - mounted > 4096 )); then
		print -r -- "df reported ${mounted:-nothing} KiB at the mount point and ${backing:-nothing} KiB for the backing store"
		return 1
	fi
}

# a mount point whose volume is gone is a plain directory, which ls lists as well
volume_answers() {
	[[ -n "$(mounted_source "$1")" ]] && ls "$1"
}

# Prints a file's modification and access time as touch -t takes them.
times_of() {
	stat -f '%Sm %Sa' -t %Y%m%d%H%M "$1"
}

# move_with_open_file <directory> <target>: moves a directory while a file in it is open, and writes to the file before and after
move_with_open_file() {
	/usr/bin/perl -e 'open(my $file, ">", "$ARGV[0]/open.txt") or die "open: $!"; syswrite($file, "before") or die "write: $!"; rename($ARGV[0], $ARGV[1]) or die "rename: $!"; syswrite($file, " and after") or die "write: $!"; close($file) or die "close: $!"' "$1" "$2"
}

# rename_onto <source> <target>: renames with rename(2), which replaces an existing directory. mv would move the source into it.
rename_onto() {
	/usr/bin/perl -e 'rename($ARGV[0], $ARGV[1]) or die "rename: $!\n"' "$1" "$2"
}

# rename_onto_held <source> <target>: renames the source onto the target while a descriptor holds the target open, as Preview's File > Save does while filecoord holds the document
rename_onto_held() {
	/usr/bin/perl -e 'open(my $held, "<", $ARGV[1]) or die "open: $!\n"; rename($ARGV[0], $ARGV[1]) or die "rename: $!\n"; close($held) or die "close: $!\n"' "$1" "$2"
}

# lists_backing_names <directory on the volume> <backing directory> [-l]: ls on the volume, with -l if given, names exactly the entries of the backing directory, and neither ls fails
lists_backing_names() {
	local backing mounted
	backing="$(ls "$2")" || return 1
	if [[ "${3:-}" == -l ]]; then
		mounted="$(ls -l "$1")" || return 1
		mounted="$(print -r -- "$mounted" | awk 'NR > 1 { print $NF }')"
	else
		mounted="$(ls "$1")" || return 1
	fi
	[[ "$mounted" == "$backing" ]]
}

# requests_between <first name> <second name> <start of a request>: counts the requests that the program's log shows between the lookups of the two names and that start with the third argument, such as "SyncRequest[". BridgeSession traces every request it serves. Prints nothing unless the log shows both lookups.
requests_between() {
	LC_ALL=C awk -v from="name=$1]" -v to="name=$2]" -v kind="BridgeSession - $3" -f /dev/fd/4 "$PROGRAM_LOG" 4<<'AWK'
!index($0, "BridgeSession - ") { next }
index($0, from) { opened = 1; inside = 1; next }
opened && index($0, to) { closed = 1; inside = 0 }
inside && index($0, kind) { count++ }
END { if (opened && closed) print count + 0 }
AWK
}

# writes_before <offset> <node> <name>: prints how many WRITEs of the node the program's log traces from the byte offset up to the lookup of the name, and nothing when that lookup is missing
writes_before() {
	tail -c "+$(($1 + 1))" "$PROGRAM_LOG" | LC_ALL=C awk -v kind="BridgeSession - WriteRequest[nodeId=$2," -v to="name=$3]" -f /dev/fd/4 4<<'AWK'
!index($0, "BridgeSession - ") { next }
index($0, to) { print count + 0; exit }
index($0, kind) { count++ }
AWK
}

# node_of <name> <requests>: prints the node id that the last reply to one of the requests gave the item of that name in the program's log. <requests> is an alternation such as Create|Lookup.
node_of() {
	LC_ALL=C sed -n -E "s/.*BridgeSession - ($2)Request\\[[^]]*name=$1[],].*-> ($2)Response\\[attributes=Attributes\\[[^]]*nodeId=([0-9]+),.*/\\3/p" "$PROGRAM_LOG" | tail -n 1
}

# mode_requested <node>: the program's log shows a SETATTR of the node that sets the mode alone
mode_requested() {
	[[ -n "$1" ]] && grep -q -F "BridgeSession - SetattrRequest[nodeId=$1, valid=2," "$PROGRAM_LOG"
}

# sync_and_reopen <directory>: creates a file, writes to it, syncs it twice and closes it in one process, then reads it with cat. Looks up the missing names mark-1 to mark-6 between and around these steps, which marks them in the program's log.
sync_and_reopen() {
	/usr/bin/perl -e 'use IO::Handle; use Fcntl; my $d = $ARGV[0]; lstat("$d/mark-1"); sysopen(my $file, "$d/reopened.txt", O_WRONLY | O_CREAT | O_EXCL, 0644) or die "open: $!"; syswrite($file, "data") or die "write: $!"; lstat("$d/mark-2"); $file->sync or die "fsync: $!"; lstat("$d/mark-3"); $file->sync or die "fsync: $!"; lstat("$d/mark-4"); close($file) or die "close: $!"; lstat("$d/mark-5")' "$1" || return 1
	cat "$1/reopened.txt" > /dev/null || return 1
	/usr/bin/perl -e 'lstat($ARGV[0])' "$1/mark-6"
}

write_and_fsync() {
	/usr/bin/perl -e 'use IO::Handle; open(my $file, ">", $ARGV[0]) or die "open: $!"; syswrite($file, "synced") or die "write: $!"; $file->sync or die "fsync: $!"; close($file) or die "close: $!"' "$1"
}

# Creates a file with mode 0444, whatever the caller's umask, and writes to it through the descriptor that created it.
create_read_only() {
	/usr/bin/perl -e 'use Fcntl; umask(0); sysopen(my $file, $ARGV[0], O_WRONLY | O_CREAT | O_EXCL, 0444) or die "open: $!"; syswrite($file, "data") or die "write: $!"; close($file) or die "close: $!"' "$1"
}

# replace_xattr <file> <name> <value>: sets an extended attribute that has to exist already, with setxattr and XATTR_REPLACE
replace_xattr() {
	/usr/bin/perl -e 'syscall(236, $ARGV[0], $ARGV[1], $ARGV[2], length($ARGV[2]), 0, 4) == 0 or die "setxattr: $!"' "$1" "$2" "$3"
}

# set_mode_and_time <file> <mode> <seconds>: sets a mode and a modification time in one setattrlist call, so that both reach the volume in one request. The buffer holds the values for ATTR_CMN_MODTIME and ATTR_CMN_ACCESSMASK.
set_mode_and_time() {
	/usr/bin/perl -e 'my $list = pack("S S L5", 5, 0, 0x400 | 0x20000, 0, 0, 0, 0); my $buffer = pack("q q L", $ARGV[2], 0, oct($ARGV[1])); syscall(221, $ARGV[0], $list, $buffer, length($buffer), 0) == 0 or die "setattrlist: $!"' "$1" "$2" "$3"
}

# chmod_across_swap <file on the volume> <its backing entry> <link target>: opens the file, replaces its backing entry with a link to the target, and sets mode 0755 through the descriptor, which still names the item the volume showed as a file
chmod_across_swap() {
	/usr/bin/perl -e 'open(my $file, "<", $ARGV[0]) or die "open: $!\n"; unlink($ARGV[1]) or die "unlink: $!\n"; symlink($ARGV[2], $ARGV[1]) or die "symlink: $!\n"; chmod(0755, $file) or die "chmod: $!\n"; close($file) or die "close: $!\n"' "$1" "$2" "$3"
}

create_socket() {
	/usr/bin/perl -e 'use IO::Socket::UNIX; IO::Socket::UNIX->new(Local => $ARGV[0]) or die "socket: $!"' "$1"
}

create_with_umask() {
	(umask "$1" && : > "$2")
}

# create_files <directory> <count>
create_files() {
	local i
	mkdir "$1" || return 1
	for i in {1..$2}; do
		: > "$1/file-$i" || return 1
	done
}

# create_tree <directory>: creates the directory with a directory B in it that holds 1,442 files and 300 directories that each hold a file and two empty directories. With the directory itself, these are 2,644 entries.
create_tree() {
	local i
	mkdir -p "$1/B" || return 1
	for i in {1..1442}; do
		: > "$1/B/file-$i" || return 1
	done
	for i in {1..300}; do
		mkdir -p "$1/B/dir-$i/empty-1" "$1/B/dir-$i/empty-2" && : > "$1/B/dir-$i/file" || return 1
	done
}

# create_directories <directory> <count> <files>: creates the directory with that many directories in it, each with that many files
create_directories() {
	local i
	mkdir "$1" || return 1
	for i in {1..$2}; do
		create_files "$1/dir-$i" "$3" || return 1
	done
}

# walk_in_parallel <directory> <walkers> <rounds> <files>: in every round, that many find list the files below the directory at once. Fails if a find fails or reports an error, or if a walk names a file twice, more files than there are, or fewer than 99 % of them. macOS itself ends a listing early now and then while several processes list a directory, which leaves a walk a few names short. The number of such walks is left in the file short-walks of the scenario's directory.
walk_in_parallel() {
	local directory="$1" output="$SCENARIO_DIR/walks" round walker pid duplicates
	integer walkers=$2 rounds=$3 files=$4 names short=0 failed=0
	typeset -a pids
	mkdir -p "$output" || return 1
	for round in {1..$rounds}; do
		pids=()
		for walker in {1..$walkers}; do
			/usr/bin/find "$directory" -type f > "$output/$walker.out" 2> "$output/$walker.err" &
			pids+=($!)
		done
		for pid in $pids; do
			wait $pid || failed=1
		done
		for walker in {1..$walkers}; do
			names=$(wc -l < "$output/$walker.out") || return 1
			duplicates="$(sort "$output/$walker.out" | uniq -d)" || return 1
			if [[ -s "$output/$walker.err" ]]; then
				print -r -- "round $round, walk $walker: $(head -n 3 "$output/$walker.err")"
				failed=1
			elif [[ -n "$duplicates" ]]; then
				print -r -- "round $round, walk $walker named a file twice"
				failed=1
			elif (( names > files || names * 100 < files * 99 )); then
				print -r -- "round $round, walk $walker named $names of $files files"
				failed=1
			elif (( names < files )); then
				short+=1
			fi
		done
	done
	print -r -- "$short" > "$SCENARIO_DIR/short-walks" || return 1
	return $failed
}

# continuations_without_verifier <offset>: reads the requests BridgeSession traced from that offset of the program's log on. Fails if a READDIR that continues a listing without its verifier failed, or if there is no READDIR at all. Leaves the number of such requests that were served in the file served-without-verifier of the scenario's directory.
continuations_without_verifier() {
	tail -c +$(( $1 + 1 )) "$PROGRAM_LOG" | LC_ALL=C awk -v served_file="$SCENARIO_DIR/served-without-verifier" -f /dev/fd/4 4<<'AWK'
!/BridgeSession - ReaddirRequest\[/ { next }
{ listings++ }
!/ReaddirRequest\[nodeId=[0-9]+, cookie=[1-9-][0-9]*, verifier=0, / { next }
/ -> Failure\[/ { failed++; if (failed <= 3) print }
/ -> ReaddirResponse\[/ { served++ }
END {
	if (!listings) {
		print "the log shows no READDIR"
		exit 1
	}
	print served + 0 > served_file
	exit failed > 0
}
AWK
}

# count_tree <directory>: prints the number of entries in the directory and below it, the directory included. Descends into each directory as soon as its parent's listing names it and continues that listing afterwards, as a walk that goes depth-first without reading a directory to its end does. find interleaves listings as well, but not on every run.
count_tree() {
	/usr/bin/perl - "$1" <<'PERL'
sub count {
	my ($directory) = @_;
	opendir(my $handle, $directory) or die "opendir $directory: $!\n";
	my $count = 1;
	$! = 0;
	while (defined(my $name = readdir($handle))) {
		next if $name eq "." || $name eq "..";
		$count += -d "$directory/$name" && !-l "$directory/$name" ? count("$directory/$name") : 1;
		$! = 0;
	}
	die "readdir $directory: $!\n" if $!;
	return $count;
}
print count($ARGV[0]), "\n";
PERL
}

# list_across_changes <directory> <other directory> ...: reads 50 names of the directory, creates a file in it and lists the other directories, then reads the directory to its end. Prints the number of names it read.
list_across_changes() {
	/usr/bin/perl - "$@" <<'PERL'
my ($directory, @others) = @ARGV;
opendir(my $handle, $directory) or die "opendir: $!\n";
my $count = 0;
for (1 .. 50) {
	defined(readdir($handle)) or die "the listing ended after $count names\n";
	$count++;
}
open(my $file, ">", "$directory/created-meanwhile") or die "create: $!\n";
close($file) or die "close: $!\n";
system("/bin/sh", "-c", q{ls "$@" > /dev/null}, "sh", @others) == 0 or die "ls failed\n";
$! = 0;
$count++ while defined(readdir($handle));
die "readdir: $!\n" if $!;
print "$count\n";
PERL
}

# touch_extreme <date> <file> [<seconds>]: sets a date the volume may refuse. touch may fail with "Invalid argument". If it succeeds, stat must show the date, or <seconds>, the time the date is known to be cut down to.
touch_extreme() {
	local output shown
	if output="$(touch -t "$1" "$2" 2>&1)"; then
		shown="$(stat -f '%Sm %m' -t %Y%m%d%H%M "$2")"
		if [[ -z "$shown" || ( "${shown% *}" != "$1" && "${shown#* }" != "${3:-}" ) ]]; then
			print -r -- "stat shows $shown"
			return 1
		fi
	elif [[ "$output" != *"Invalid argument"* ]]; then
		print -r -- "$output"
		return 1
	fi
}

# read_while_renamed <directory> <expected content>: opens moving/held.bin, then 20 times renames moving to moved, reads the file through the open descriptor and renames it back
read_while_renamed() {
	/usr/bin/perl - "$1" "$2" <<'PERL'
my ($directory, $expected) = @ARGV;
open(my $source, "<", $expected) or die "open: $!\n";
my $want = do { local $/; <$source> };
open(my $held, "<", "$directory/moving/held.bin") or die "open: $!\n";
for (1 .. 20) {
	rename("$directory/moving", "$directory/moved") or die "rename: $!\n";
	sysseek($held, 0, 0);
	my ($read, $chunk) = ("", "");
	$read .= $chunk while sysread($held, $chunk, 65536);
	$read eq $want or die "the held file reads differently\n";
	rename("$directory/moved", "$directory/moving") or die "rename back: $!\n";
}
PERL
}

# any_alive <pid> ...: whether one of the processes is still running
any_alive() {
	local pid
	for pid in "$@"; do
		kill -0 $pid 2> /dev/null && return 0
	done
	return 1
}

# seed_parallel <directory>: writes the two source files of check_parallel into the scenario's directory and copies them to the files below <directory> that parallel_work reads
seed_parallel() {
	local first="$SCENARIO_DIR/first.bin" second="$SCENARIO_DIR/second.bin"
	head -c 262144 /dev/urandom > "$first" && head -c 262144 /dev/urandom > "$second" || return 1
	# one level down, since a listing that finds a name and then reads its attributes may miss it while it is renamed
	mkdir -p "$1/renaming/moving" && cp "$first" "$1/read-first.bin" && cp "$second" "$1/read-second.bin" && cp "$first" "$1/renaming/moving/held.bin"
}

# parallel_work <directory> <first source> <second source>: two loops write files while a third lists the directory, three more read the files of seed_parallel, and one renames a subdirectory back and forth while a file in it is read through a descriptor that stays open
parallel_work() {
	local directory="$1" first="$2" second="$3" i worker
	integer lister failed=0
	typeset -a workers
	(for i in {1..20}; do cp "$first" "$directory/first-$i.bin" || exit 1; done) &
	workers+=($!)
	(for i in {1..20}; do cp "$second" "$directory/second-$i.bin" || exit 1; done) &
	workers+=($!)
	(for i in {1..20}; do cmp "$first" "$directory/read-first.bin" || exit 1; done) &
	workers+=($!)
	(for i in {1..20}; do cmp "$first" "$directory/read-first.bin" || exit 1; done) &
	workers+=($!)
	(for i in {1..20}; do cmp "$second" "$directory/read-second.bin" || exit 1; done) &
	workers+=($!)
	read_while_renamed "$directory/renaming" "$first" &
	workers+=($!)
	# ends by itself once the others have, so that it does not outlive an interrupted run
	(while any_alive $workers; do ls -l "$directory" > /dev/null || exit 1; done) &
	lister=$!
	for worker in $workers; do
		wait $worker || failed=1
	done
	wait $lister || failed=1
	return $failed
}

# parallel_writes_intact <directory> <first source> <second source>: every file holds what its loop wrote, read by two readers at once
parallel_writes_intact() {
	local i
	integer reader
	(for i in {1..20}; do cmp -s "$2" "$1/first-$i.bin" || exit 1; done) &
	reader=$!
	for i in {1..20}; do
		if ! cmp -s "$3" "$1/second-$i.bin"; then
			wait $reader
			return 1
		fi
	done
	wait $reader
}

# remove_while_open <file> <content> <directory> ...: removes a file while it is open and prints an "ok" or "not ok" line per expectation. None of the directories may list the file while it is open or afterwards, nor an .nfs.* entry, which FSKit's own emulation of such files would leave.
remove_while_open() {
	/usr/bin/perl - "$@" <<'PERL'
use strict;
use Fcntl qw(SEEK_SET SEEK_END);
my ($path, $content, @directories) = @ARGV;
my ($name) = $path =~ m{([^/]+)$};
sub report {
	my ($ok, $description) = @_;
	print(($ok ? "ok " : "not ok "), $description, "\n");
}
sub leftovers {
	my @found;
	for my $directory (@directories) {
		opendir(my $handle, $directory) or return ("$directory: $!");
		push(@found, grep { $_ eq $name || /^\.nfs\./ } readdir($handle));
	}
	return @found;
}
open(my $file, "+<", $path) or die "open: $!\n";
report(unlink($path), "a file that is open is removed");
report(!leftovers(), "no listing shows it or an .nfs entry while it is open");
my $read = "";
sysseek($file, 0, SEEK_SET);
sysread($file, $read, length($content) + 1);
report($read eq $content, "it still reads from the start");
sysseek($file, 0, SEEK_END);
my $written = syswrite($file, "x" x 4096);
report(defined($written) && $written == 4096 && (stat($file))[7] == length($content) + 4096, "it reports its size after growing by 4,096 bytes");
report(close($file), "it closes");
report(!leftovers(), "no listing shows it or an .nfs entry after it is closed");
PERL
}

# check_basics <mount point> <directory to confirm in>: changes are confirmed in the backing directory, or through the mount point where that holds no readable files
check_basics() {
	local mnt="$1" confirm="$2"
	check "ls -la lists the root" ls -la "$mnt"
	check "echo creates a file" echo_to one "$mnt/file.txt"
	check "echo appends to it" append_to two "$mnt/file.txt"
	check "cat reads it" test "$(cat "$mnt/file.txt")" = $'one\ntwo'
	check "the file holds both lines" test "$(cat "$confirm/file.txt")" = $'one\ntwo'
	check "truncate shrinks the file" truncate -s 3 "$mnt/file.txt"
	check "the shrunk file reports its size" test "$(stat -f %z "$mnt/file.txt")" -eq 3
	check "the shrunk file keeps its first bytes" test "$(cat "$confirm/file.txt")" = one
	check "truncate grows the file" truncate -s 4096 "$mnt/file.txt"
	check "the grown file reports its size" test "$(stat -f %z "$mnt/file.txt")" -eq 4096
	check "the grown file has that size" test "$(wc -c < "$confirm/file.txt")" -eq 4096
	check "the grown file is filled with zeros" test "$(tail -c +4 "$confirm/file.txt" | LC_ALL=C tr -d '\0' | wc -c)" -eq 0
	check "mkdir creates a directory" mkdir "$mnt/dir"
	check "the directory exists" test -d "$confirm/dir"
	check "echo creates a second file" echo_to replacement "$mnt/other.txt"
	check "mv moves a file over an existing file" mv "$mnt/other.txt" "$mnt/file.txt"
	check "the replaced file has the new content" test "$(cat "$confirm/file.txt")" = replacement
	check "the moved file is gone" test ! -e "$confirm/other.txt"
	check "echo creates a file to hold open" echo_to held "$mnt/held.txt"
	check "echo creates a file to replace it with" echo_to saved "$mnt/saved.txt"
	check "rename replaces a file that is held open" rename_onto_held "$mnt/saved.txt" "$mnt/held.txt"
	check "the file replaced while held open has the new content" test "$(cat "$confirm/held.txt")" = saved
	check "mv moves a directory that contains an open file" move_with_open_file "$mnt/dir" "$mnt/moved"
	check "the open file took both writes" test "$(cat "$confirm/moved/open.txt")" = "before and after"
	check "the directory is gone from its old place" test ! -e "$confirm/dir"
	check "rm removes a file" rm "$mnt/moved/open.txt"
	check "rmdir removes a directory" rmdir "$mnt/moved"
	check "both are gone" test ! -e "$confirm/moved"
}

# check_parallel <mount point> <directory to confirm in>: needs seed_parallel run for the directory parallel
check_parallel() {
	local first="$SCENARIO_DIR/first.bin" second="$SCENARIO_DIR/second.bin"
	check "two loops write files while one lists the directory, three read files, and one renames a directory with a file open in it" parallel_work "$1/parallel" "$first" "$second"
	check "every file holds what was written" parallel_writes_intact "$2/parallel" "$first" "$second"
	check "the file read through the renamed directory is intact" cmp "$first" "$2/parallel/renaming/moving/held.bin"
}

# --- scenarios ---
#
# Each scenario mounts volumes of its own, so that a volume that loses its extension costs one scenario.
# Fixtures are placed in the backing directory before it is mounted, since nothing else may modify a mounted directory. Only the first read of a fixture is sure to reach the adapter: a cache may answer for what was read or written through the mount before.

basics() {
	echo tagged > "$SCENARIO_DIR/tagged.txt"
	xattr -w user.smoke value "$SCENARIO_DIR/tagged.txt"
	check "the fixture carries an attribute" xattr -p user.smoke "$SCENARIO_DIR/tagged.txt"
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	check_basics "$MNT" "$BACKING"
	# on a volume that took no extended attributes, macOS would keep them in companion files in the backing directory
	check "xattr -w is accepted" xattr -w user.smoke value "$MNT/file.txt"
	check_fails "the attribute is not stored" "No such xattr" xattr -p user.smoke "$MNT/file.txt"
	check_fails "xattr -d finds no attribute to remove" "No such xattr" xattr -d user.smoke "$MNT/file.txt"
	check_fails "setxattr finds no attribute to replace" "Attribute not found" replace_xattr "$MNT/file.txt" user.smoke value
	check "cp copies a file that carries an attribute" cp "$SCENARIO_DIR/tagged.txt" "$MNT/tagged.txt"
	check "the copy has the content" test "$(cat "$BACKING/tagged.txt")" = tagged
	check "the backing directory holds no companion file" no_companion_files "$BACKING"
	# fseventsd looks for .fseventsd/no_log right after the mount. Where the file is missing, it creates .fseventsd and keeps its log in it, which ends up in the backing directory.
	check "the volume shows .fseventsd/no_log" test -f "$MNT/.fseventsd/no_log"
	check "the backing directory holds no .fseventsd" test ! -e "$BACKING/.fseventsd"
	unmount_volume "$SCENARIO" "$MNT"
}

# reads and writes larger than a frame, which holds 1 MiB
io() {
	local source="$SCENARIO_DIR/source.bin" expected
	head -c $(( 11 * 1024 * 1024 )) /dev/urandom > "$source"
	cp "$source" "$BACKING/cat-fixture.bin"
	cp "$source" "$BACKING/dd-fixture.bin"
	expected="$(checksum < "$source")"
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	check "cat reads a file larger than 10 MiB" test "$(cat "$MNT/cat-fixture.bin" | checksum)" = "$expected"
	check "dd reads another in blocks of 4 MiB" test "$(dd if="$MNT/dd-fixture.bin" bs=4m 2> /dev/null | checksum)" = "$expected"
	check "cp writes a file larger than 10 MiB" cp "$source" "$MNT/cp.bin"
	check "the copy is intact" test "$(checksum < "$BACKING/cp.bin")" = "$expected"
	check "dd writes it in blocks of 4 MiB" dd if="$source" of="$MNT/dd.bin" bs=4m
	check "that copy is intact" test "$(checksum < "$BACKING/dd.bin")" = "$expected"
	check "fsync on a written file succeeds" write_and_fsync "$MNT/synced.txt"
	check "the synced file holds what was written" test "$(cat "$BACKING/synced.txt")" = synced
	# the extension answers two requests itself: an open of a file it created, and a sync with nothing written since the last one
	check "a file is created, written, synced twice, closed and read" sync_and_reopen "$MNT"
	# once the program has replied, the log holds every request served before
	request sync "$SCENARIO"
	# a reclaim between the close and cat would give the file a new node
	local created="$(node_of reopened.txt Create)" reopened="$(node_of reopened.txt 'Create|Lookup')"
	check "the program's log shows the file created" test -n "$created"
	# counted for the file alone, since macOS opens the root now and then
	check "the open after creating the file does not reach the server" test "$(requests_between mark-1 mark-5 "OpenRequest[nodeId=$created,")" = 0
	# from the create on, since a sync FSKit asks for before a reclaim may come before the first fsync
	check "a sync after creating and writing the file reaches the server" test "$(requests_between mark-1 mark-3 'SyncRequest[')" -ge 1
	check "the second sync, with nothing written since, does not" test "$(requests_between mark-3 mark-4 'SyncRequest[')" = 0
	check "cat after the close opens the file on the server" test "$(requests_between mark-5 mark-6 "OpenRequest[nodeId=$reopened,")" -ge 1
	check "df shows the backing store's free space after the copies" shows_space_of "$MNT" "$BACKING"
	unmount_volume "$SCENARIO" "$MNT"
}

# a directory large enough to be listed in several pages
listing() {
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	check "5,000 files are created in one directory" create_files "$MNT/many" 5000
	check "the backing directory holds all of them" test "$(ls "$BACKING/many" | wc -l)" -eq 5000
	check "ls lists each of them once" lists_backing_names "$MNT/many" "$BACKING/many"
	check "ls -l lists each of them once" lists_backing_names "$MNT/many" "$BACKING/many" -l
	check "20 other directories are created" mkdir -p "$MNT/others/"{1..20}
	# a listing in progress shows the directory as it was when the listing started: the 5,000 files, . and ..
	check "a listing that continues after a create in its directory and listings of 20 others has every name it started with" test "$(list_across_changes "$MNT/many" "$MNT/others/"{1..20})" = 5002
	check "rm -r removes the directory" rm -r "$MNT/many"
	check "the backing directory holds it no longer" test ! -e "$BACKING/many"
	unmount_volume "$SCENARIO" "$MNT"
}

modes() {
	local swapped
	touch -t 201501010000 "$BACKING/times.txt"
	: > "$BACKING/combined.txt"
	chmod 644 "$BACKING/combined.txt"
	: > "$BACKING/unreadable.txt"
	chmod 000 "$BACKING/unreadable.txt"
	: > "$BACKING/swapped.txt"
	: > "$SCENARIO_DIR/outside.txt"
	chmod 600 "$SCENARIO_DIR/outside.txt"
	# without a source of changes, for the checks of a file replaced with a link at the end
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" nosource || return 0
	check "a file created with mode 0444 is written through its descriptor" create_read_only "$MNT/read-only.txt"
	check "it holds what was written" test "$(cat "$BACKING/read-only.txt")" = data
	check "it has mode 0444" test "$(stat -f %Lp "$BACKING/read-only.txt")" = 444
	check "mkdir -m 0700 creates a directory" mkdir -m 0700 "$MNT/private"
	check "it has mode 0700" test "$(stat -f %Lp "$BACKING/private")" = 700
	check "a file is created under umask 077" create_with_umask 077 "$MNT/umask-077.txt"
	check "it has mode 0600" test "$(stat -f %Lp "$BACKING/umask-077.txt")" = 600
	check "a file is created under umask 0" create_with_umask 0 "$MNT/umask-0.txt"
	check "it has mode 0666" test "$(stat -f %Lp "$BACKING/umask-0.txt")" = 666
	check "chmod changes a mode" chmod 640 "$MNT/umask-0.txt"
	check "it has mode 0640" test "$(stat -f %Lp "$BACKING/umask-0.txt")" = 640
	check "touch -m sets the modification time" touch -m -t 202001020304 "$MNT/times.txt"
	check "stat shows it, and the access time unchanged" test "$(times_of "$MNT/times.txt")" = "202001020304 201501010000"
	check "the backing directory has both times" test "$(times_of "$BACKING/times.txt")" = "202001020304 201501010000"
	check "touch -a sets the access time" touch -a -t 202102030405 "$MNT/times.txt"
	check "stat shows it, and the modification time unchanged" test "$(times_of "$MNT/times.txt")" = "202001020304 202102030405"
	check "the backing directory has both times" test "$(times_of "$BACKING/times.txt")" = "202001020304 202102030405"
	check "a date before 1970 is applied or refused" touch_extreme 196001010000 "$MNT/times.txt"
	check "the volume answers afterwards" volume_answers "$MNT"
	# the JDK sets no time later than the largest number of nanoseconds a long holds, in the year 2262
	check "a date far in the future is applied, cut down or refused" touch_extreme 999912312359 "$MNT/times.txt" 9223372036
	check "the volume answers afterwards" volume_answers "$MNT"
	check "one request sets mode 0200 and a modification time" set_mode_and_time "$MNT/combined.txt" 0200 1500000000
	check "stat shows both" test "$(stat -f '%Lp %m' "$MNT/combined.txt")" = "200 1500000000"
	check "the backing directory has both" test "$(stat -f '%Lp %m' "$BACKING/combined.txt")" = "200 1500000000"
	check_fails "touch is refused on a file its owner may not read" "Permission denied" touch -t 202001020304 "$MNT/unreadable.txt"
	# Setting a mode follows a link, so the adapter has to notice by itself that an entry it has shown as a file became one. The entry is replaced in the backing directory, against the rule for fixtures: replaced through the mount, it would be a new entry to the adapter.
	# A chmod by path would look the name up again if macOS had dropped the file, and then rightly follow the link, so the mode goes through a descriptor opened before the swap. Without a source of changes, nothing tells the server of the link before the request arrives, so only its own read of the type can notice it.
	check "the volume shows another file as a regular file" test -f "$MNT/swapped.txt"
	request sync "$SCENARIO"
	swapped="$(node_of swapped.txt Lookup)"
	check "chmod through a descriptor succeeds after the file was replaced with a link" chmod_across_swap "$MNT/swapped.txt" "$BACKING/swapped.txt" "$SCENARIO_DIR/outside.txt"
	request sync "$SCENARIO"
	check "the mode reached the volume as a request for the file's node" mode_requested "$swapped"
	check "the link's target keeps its mode" test "$(stat -f %Lp "$SCENARIO_DIR/outside.txt")" = 600
	unmount_volume "$SCENARIO" "$MNT"
}

renames() {
	echo content > "$BACKING/file.txt"
	mkdir -p "$BACKING/dir" "$BACKING/outer/inner"
	echo kept > "$BACKING/outer/inner/kept.txt"
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	check "mv renames a file within its directory" mv "$MNT/file.txt" "$MNT/renamed.txt"
	check "the backing directory holds the new name" test "$(entries "$BACKING")" = $'dir\nouter\nrenamed.txt'
	check "mv moves it into another directory" mv "$MNT/renamed.txt" "$MNT/dir/moved.txt"
	check "the backing directory holds it there" test "$(cat "$BACKING/dir/moved.txt")" = content
	check "it is gone from its old place" test "$(entries "$BACKING")" = $'dir\nouter'
	check_fails "moving a directory below itself is refused" "Invalid argument" mv "$MNT/outer" "$MNT/outer/inner/moved"
	check "the tree is intact" test "$(cat "$BACKING/outer/inner/kept.txt")" = kept
	unmount_volume "$SCENARIO" "$MNT"
}

# names in both Unicode forms, given as bytes so that they do not depend on the locale
names() {
	local a_composed=$'\xc3\xa4.txt' a_decomposed=$'a\xcc\x88.txt' u_decomposed=$'u\xcc\x88.txt'
	local o_decomposed=$'o\xcc\x88.txt' o_composed=$'\xc3\xb6.txt'
	echo fixture > "$BACKING/$u_decomposed"
	echo cased > "$BACKING/File.txt"
	mkdir -p "$BACKING/hidden/emptied" "$BACKING/hidden/src" "$BACKING/hidden/dst" "$BACKING/hidden/kept"
	: > "$BACKING/hidden/._hidden"
	: > "$BACKING/hidden/.DS_Store"
	: > "$BACKING/hidden/visible"
	: > "$BACKING/hidden/emptied/._x"
	: > "$BACKING/hidden/emptied/.DS_Store"
	: > "$BACKING/hidden/src/content"
	# no ._ file: rmdir on the backing disk deletes those of a directory that holds nothing else, so the rename would succeed without the server's cleanup
	: > "$BACKING/hidden/dst/.DS_Store"
	: > "$BACKING/hidden/kept/._x"
	: > "$BACKING/hidden/kept/.DS_Store"
	: > "$BACKING/hidden/kept/keep"
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	check "a file is created under a composed name" echo_to composed "$MNT/$a_composed"
	check "it is found under the decomposed name" test "$(cat "$MNT/$a_decomposed")" = composed
	check "a file is created under a decomposed name" echo_to decomposed "$MNT/$o_decomposed"
	check "it is found under the composed name" test "$(cat "$MNT/$o_composed")" = decomposed
	check "the backing directory stores it composed" test "$(entries "$BACKING" | LC_ALL=C grep -c -x -F -e "$o_composed")" -eq 1
	check "each is one file there" test "$(entries "$BACKING" | wc -l)" -eq 5
	check "a name stored decomposed is listed" test "$(ls "$MNT" | LC_ALL=C grep -c -x -F -e "$u_decomposed")" -eq 1
	check "it opens" test "$(cat "$MNT/$u_decomposed")" = fixture
	check_fails "a name that differs in case is absent" "No such file or directory" cat "$MNT/file.txt"
	check "ls -A leaves ._hidden and .DS_Store out" test "$(entries "$MNT/hidden" | LC_ALL=C sort)" = $'dst\nemptied\nkept\nsrc\nvisible'
	check_fails "stat finds no ._hidden" "No such file or directory" stat "$MNT/hidden/._hidden"
	check_fails "stat finds no .DS_Store" "No such file or directory" stat "$MNT/hidden/.DS_Store"
	check_fails "touch cannot create ._new" "Operation not permitted" touch "$MNT/hidden/._new"
	check_fails "mkdir cannot create ._new" "Operation not permitted" mkdir "$MNT/hidden/._new"
	check_fails "ln -s cannot create ._new" "Operation not permitted" ln -s visible "$MNT/hidden/._new"
	check_fails "mv cannot rename a file to ._moved" "Operation not permitted" mv "$MNT/hidden/visible" "$MNT/hidden/._moved"
	check "the backing directory holds no new entry" test "$(entries "$BACKING/hidden" | LC_ALL=C sort)" = $'.DS_Store\n._hidden\ndst\nemptied\nkept\nsrc\nvisible'
	check "rmdir removes a directory that holds only ._x and .DS_Store" rmdir "$MNT/hidden/emptied"
	check "the backing directory holds it no longer" test ! -e "$BACKING/hidden/emptied"
	check "rename(2) replaces a directory that holds only .DS_Store" rename_onto "$MNT/hidden/src" "$MNT/hidden/dst"
	check "the backing directory holds the moved content in its place" test "$(entries "$BACKING/hidden/dst")" = content
	check "and no source directory" test ! -e "$BACKING/hidden/src"
	check_fails "rmdir of a directory that also holds a visible file fails" "Directory not empty" rmdir "$MNT/hidden/kept"
	check "its hidden files remain in the backing directory" test "$(entries "$BACKING/hidden/kept" | LC_ALL=C sort)" = $'.DS_Store\n._x\nkeep'
	unmount_volume "$SCENARIO" "$MNT"
}

links() {
	mkdir "$BACKING/sub" "$SCENARIO_DIR/target"
	echo regular > "$BACKING/sub/regular.txt"
	echo kept > "$SCENARIO_DIR/target/kept.txt"
	ln -s "$SCENARIO_DIR/target" "$BACKING/sub/link"
	ln -s regular.txt "$BACKING/sub/relative"
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	check "ls -l shows both links as links" test "$(ls -l "$MNT/sub" 2> /dev/null | grep -c '^l')" -eq 2
	check "readlink shows the target of the link to a directory outside the volume" test "$($READ_LINK "$MNT/sub/link")" = "$SCENARIO_DIR/target"
	check "readlink shows the relative target" test "$($READ_LINK "$MNT/sub/relative")" = regular.txt
	check "cat reads a file through the relative link" test "$(cat "$MNT/sub/relative")" = regular
	check "cat reads a file through the link to the directory" test "$(cat "$MNT/sub/link/kept.txt")" = kept
	check "ln -s creates a link with a relative target" ln -s regular.txt "$MNT/sub/new-relative"
	check "the backing directory holds it with that target" test "$($READ_LINK "$BACKING/sub/new-relative")" = regular.txt
	check "cat reads a file through it" test "$(cat "$MNT/sub/new-relative")" = regular
	check "ln -s creates a link with an absolute target" ln -s "$SCENARIO_DIR/target/kept.txt" "$MNT/sub/new-absolute"
	check "the backing directory holds it with that target" test "$($READ_LINK "$BACKING/sub/new-absolute")" = "$SCENARIO_DIR/target/kept.txt"
	check "ln -s creates a link whose target is missing" ln -s missing/target.txt "$MNT/sub/new-dangling"
	check "the backing directory holds it with that target" test "$($READ_LINK "$BACKING/sub/new-dangling")" = missing/target.txt
	# macOS opens a link itself to copy it
	check "cp -P copies a link off the volume" cp -P "$MNT/sub/relative" "$SCENARIO_DIR/copied-off"
	check "the copy has the target" test "$($READ_LINK "$SCENARIO_DIR/copied-off")" = regular.txt
	check "cp -P copies a link onto the volume" cp -P "$SCENARIO_DIR/copied-off" "$MNT/sub/copied-on"
	check "the backing directory holds it with that target" test "$($READ_LINK "$BACKING/sub/copied-on")" = regular.txt
	check_fails "ln -s onto an existing name fails" "File exists" ln -s regular.txt "$MNT/sub/regular.txt"
	check_fails "ln is refused as unsupported" "Operation not supported" ln "$MNT/sub/regular.txt" "$MNT/sub/new-hardlink"
	check "the backing directory holds the fixtures and the new links, and nothing else" test "$(entries "$BACKING/sub")" = $'copied-on\nlink\nnew-absolute\nnew-dangling\nnew-relative\nregular.txt\nrelative'
	check "rm -r removes the directory that holds the links" rm -r "$MNT/sub"
	check "the backing directory holds it no longer" test ! -e "$BACKING/sub"
	check "the target outside the volume is untouched" test "$(cat "$SCENARIO_DIR/target/kept.txt")" = kept
	unmount_volume "$SCENARIO" "$MNT"
}

# below a directory that may be searched but not read, like the .Trashes directory macOS creates in a volume's root
unreadable-directory() {
	mkdir -p "$BACKING/trash/501"
	echo original > "$BACKING/trash/Entry.txt"
	echo other > "$BACKING/other.txt"
	chmod 311 "$BACKING/trash"
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	check "cat reads a file directly inside it" test "$(cat "$MNT/trash/Entry.txt")" = original
	check_fails "a name that differs in case is absent there" "No such file or directory" cat "$MNT/trash/entry.txt"
	check_fails "mv onto that name fails" "File exists" mv "$MNT/other.txt" "$MNT/trash/entry.txt"
	check "the file keeps its content" test "$(cat "$BACKING/trash/Entry.txt")" = original
	check "a file is created" echo_to content "$MNT/trash/501/file.txt"
	check "the backing directory holds it" test "$(cat "$BACKING/trash/501/file.txt")" = content
	check "mv renames it" mv "$MNT/trash/501/file.txt" "$MNT/trash/501/renamed.txt"
	check "the backing directory holds the new name" test "$(entries "$BACKING/trash/501")" = renamed.txt
	check "rm removes it" rm "$MNT/trash/501/renamed.txt"
	check "the backing directory holds it no longer" test -z "$(entries "$BACKING/trash/501")"
	unmount_volume "$SCENARIO" "$MNT"
}

open-unlinked() {
	mkdir "$BACKING/dir"
	print -n 0123456789 > "$BACKING/dir/unlinked.txt"
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	check_lines remove_while_open "$MNT/dir/unlinked.txt" 0123456789 "$MNT/dir" "$BACKING/dir" "$BACKING"
	unmount_volume "$SCENARIO" "$MNT"
}

# a failure of the backing store that reaches the caller as an I/O error only: a socket cannot be opened as a file
backend-failure() {
	create_socket "$BACKING/socket"
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	# the fs package logs what it hides from the caller
	EXPECTED_FAILURE="OPEN returns EIO."
	check_fails "cat fails on a socket with an I/O error" "Input/output error" cat "$MNT/socket"
	unmount_volume "$SCENARIO" "$MNT"
}

parallel() {
	seed_parallel "$BACKING/parallel"
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	check_parallel "$MNT" "$BACKING"
	unmount_volume "$SCENARIO" "$MNT"
}

two-mounts() {
	# the second volume's name is not ASCII, which the extension gives the volume only once it is mounted
	local second_backing="$SCENARIO_DIR/second backing" second_mnt="$SCENARIO_DIR/Smoke (1)" second_id="$SCENARIO-"$'\xc3\xbc'
	mkdir "$second_backing"
	echo one > "$BACKING/one.txt"
	echo two > "$second_backing/two.txt"
	mount_volume "$SCENARIO-1" plain rw "$BACKING" "$MNT" || return 0
	if mount_volume "$second_id" plain rw "$second_backing" "$second_mnt"; then
		check "the first has its name" test "$(volume_name "$MNT")" = "Smoke $SCENARIO-1"
		check "the second has its name" test "$(volume_name "$second_mnt")" = "Smoke $second_id"
		check "the first shows its own directory" test "$(entries "$MNT")" = one.txt
		check "the second shows its own directory" test "$(entries "$second_mnt")" = two.txt
		check "a file is written to the first" echo_to written "$MNT/written.txt"
		check "its backing directory holds it" test "$(entries "$BACKING")" = $'one.txt\nwritten.txt'
		check "it does not appear in the second" test "$(entries "$second_mnt")" = two.txt
		check "nor in its backing directory" test "$(entries "$second_backing")" = two.txt
		check "the mount table lists both" test -n "$(mounted_source "$MNT")" -a -n "$(mounted_source "$second_mnt")"
		unmount_volume "$second_id" "$second_mnt"
	fi
	unmount_volume "$SCENARIO-1" "$MNT"
}

occupied() {
	mkdir "$SCENARIO_DIR/other"
	echo content > "$BACKING/file.txt"
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	request mount "$SCENARIO-again" plain rw "$SCENARIO_DIR/other" "$MNT"
	check "a second mount at the mount point is refused" reply_is MOUNT_FAILED "Something is already mounted"
	check "the first mount still reads" test "$(cat "$MNT/file.txt")" = content
	check "it still writes" echo_to written "$MNT/written.txt"
	check "its backing directory holds what was written" test "$(cat "$BACKING/written.txt")" = written
	unmount_volume "$SCENARIO" "$MNT"
}

external-unmount() {
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	# the session ends with the umount from the shell, not with the program's unmount
	open_window
	check "umount from the shell succeeds" /sbin/umount "$MNT"
	check "the program learns that the volume went away" logged_in_window "SmokeMountMain - TERMINATED $SCENARIO"
	request unmount "$SCENARIO"
	close_window
	check "the program's unmount succeeds" reply_is UNMOUNTED
	check "the log says that there was nothing to do" test "$(tail -c +$(( WINDOW_START + 1 )) "$PROGRAM_LOG" | grep -c -F "already unmounted. Nothing to do.")" -eq 1
	check_unmounted "$SCENARIO" "$MNT"
}

busy-unmount() {
	local ready="$SCENARIO_DIR/holder-ready" refusal='`umount` returned with non-zero exit code'
	integer holder
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	(cd "$MNT" && : > "$ready" && exec sleep 600) &
	holder=$!
	BACKGROUND_PIDS+=($holder)
	until [[ -e "$ready" ]] || ! kill -0 $holder 2> /dev/null; do
		sleep 0.1
	done
	# the provider logs the output of the umount that fails
	EXPECTED_WARNING="$refusal"
	open_window
	request unmount "$SCENARIO"
	check "unmount is refused while a process works in the volume" reply_is UNMOUNT_FAILED "$refusal"
	check "the volume stays mounted" test -n "$(mounted_source "$MNT")"
	request unmount-forced "$SCENARIO"
	close_window
	check "a forced unmount succeeds" reply_is UNMOUNTED
	check_unmounted "$SCENARIO" "$MNT"
	stop_background $holder
}

read-only() {
	echo content > "$BACKING/file.txt"
	mount_volume "$SCENARIO" plain ro "$BACKING" "$MNT" || return 0
	check "reading works" test "$(cat "$MNT/file.txt")" = content
	check_fails "touch is refused" "Read-only file system" touch "$MNT/new.txt"
	check "the backing directory is unchanged" test "$(entries "$BACKING")" = file.txt
	check "the mount table lists the volume as read-only" test "$(mount_options "$MNT" | grep -c -w read-only)" -eq 1
	unmount_volume "$SCENARIO" "$MNT"
}

# nothing can be placed in a vault from outside, so every file is written through the mount and confirmed there
vault() {
	local large="$SCENARIO_DIR/large.bin"
	head -c $(( 11 * 1024 * 1024 )) /dev/urandom > "$large"
	mount_volume "$SCENARIO-1" vault rw "$BACKING" "$MNT" || return 0
	check_basics "$MNT" "$MNT"
	# check_basics removes the directory it moves, and only the reopened vault below reads what the open file took from disk rather than from the kernel's cache
	check "a directory to keep is created" mkdir "$MNT/kept"
	check "mv moves it while a file in it is open" move_with_open_file "$MNT/kept" "$MNT/kept-moved"
	# the kernel may answer the reads of these files from its cache, since they are written through the mount. The reopened vault below reads the files written in parallel uncached.
	check "the files to read in parallel are written" seed_parallel "$MNT/parallel"
	check_parallel "$MNT" "$MNT"
	check "a directory is created" mkdir "$MNT/dir"
	check "a file is created in it" echo_to 0123456789 "$MNT/dir/unlinked.txt"
	check_lines remove_while_open "$MNT/dir/unlinked.txt" $'0123456789\n' "$MNT/dir" "$MNT"
	check "ln -s creates a link in the directory" ln -s ../file.txt "$MNT/dir/link"
	check "readlink shows its target" test "$($READ_LINK "$MNT/dir/link")" = ../file.txt
	check "cat reads a file through it" test "$(cat "$MNT/dir/link")" = replacement
	check "a tree of 2,644 entries is created" create_tree "$MNT/t2"
	check "a walk that lists other directories between the pages of a listing finds every entry" test "$(count_tree "$MNT/t2")" = 2644
	check "rm -rf removes the tree" /bin/rm -rf "$MNT/t2"
	check "the volume holds it no longer" test ! -e "$MNT/t2"
	integer directories=40 files=200 walkers=6 rounds=6 walks_start
	check "$directories directories of $files files are created" create_directories "$MNT/walked" $directories $files
	# once the program has replied, the log holds every request served before
	request sync "$SCENARIO"
	walks_start=$REPLY_END
	check "$walkers find that walk them at once, $rounds times over, each name every file once, or all but a few that macOS leaves out" walk_in_parallel "$MNT/walked" $walkers $rounds $(( directories * files ))
	request sync "$SCENARIO"
	# macOS continues a listing without its verifier now and then while several processes list one directory
	check "no listing that was continued without its verifier failed" continuations_without_verifier $walks_start
	print -r -- "        $(cat "$SCENARIO_DIR/short-walks" 2> /dev/null || echo "?") of $(( walkers * rounds )) walks came back short, $(cat "$SCENARIO_DIR/served-without-verifier" 2> /dev/null || echo "?") continuations without a verifier were served"
	check "rm -rf removes the directories" /bin/rm -rf "$MNT/walked"
	check "cp writes a file larger than 10 MiB" cp "$large" "$MNT/large.bin"
	# no operation may come between the write and df, since every reply refreshes the free space the volume reports
	check "df shows the backing store's free space right after the write" shows_space_of "$MNT" "$BACKING"
	unmount_volume "$SCENARIO-1" "$MNT"
	# reopens the vault from disk as a new volume
	mount_volume "$SCENARIO-2" vault rw "$BACKING" "$MNT" || return 0
	check "the reopened vault holds the file that replaced another" test "$(cat "$MNT/file.txt")" = replacement
	check "it holds the file that replaced one held open" test "$(cat "$MNT/held.txt")" = saved
	check "it holds the files written in parallel" parallel_writes_intact "$MNT/parallel" "$SCENARIO_DIR/first.bin" "$SCENARIO_DIR/second.bin"
	check "it holds the large file" cmp -s "$large" "$MNT/large.bin"
	check "it holds what the file took before and after its directory moved" test "$(cat "$MNT/kept-moved/open.txt")" = "before and after"
	check "it holds nothing that was removed" test "$(entries "$MNT")" = $'dir\nfile.txt\nheld.txt\nkept-moved\nlarge.bin\nparallel'
	check "the directory of the removed file holds nothing but the link" test "$(entries "$MNT/dir")" = link
	check "the link still has its target" test "$($READ_LINK "$MNT/dir/link")" = ../file.txt
	unmount_volume "$SCENARIO-2" "$MNT"
}

# The volume serves the user who mounted it and root, and refuses every other account. Root is not checked: no volume that refuses root can be mounted.
access() {
	echo fixture > "$BACKING/fixture.txt"
	echo held > "$BACKING/held.txt"
	mkdir "$BACKING/dir"
	echo inner > "$BACKING/dir/inner.txt"
	ln -s inner.txt "$BACKING/dir/link"
	# the work directory is the script's alone. The other account has to get through it and the scenario's directory to the mount point, whatever its group and the umask.
	chmod go+x "$WORK_DIR" "$SCENARIO_DIR"
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" || return 0
	# a refusal below counts only if it is not the path to the mount point that refuses
	check "the other account reaches the directory of the mount point" as_other test -x "$SCENARIO_DIR"
	check_fails "the other account cannot list the volume" "Permission denied" as_other ls "$MNT"
	check_fails "it cannot read a file's attributes" "Permission denied" as_other stat "$MNT/fixture.txt"
	check_fails "it cannot read a file" "Permission denied" as_other cat "$MNT/fixture.txt"
	check_fails "it cannot create a file" "Permission denied" as_other touch "$MNT/foreign.txt"
	check_fails "it cannot create a directory" "Permission denied" as_other mkdir "$MNT/foreign"
	check_fails "it cannot remove a file" "Permission denied" as_other rm -f "$MNT/dir/inner.txt"
	check_fails "it cannot create a link" "Permission denied" as_other ln -s fixture.txt "$MNT/foreign-link"
	check_fails "it cannot read a link" "Permission denied" as_other $READ_LINK "$MNT/dir/link"
	# a lookup leaves the link in the kernel's cache without its target, which the volume is then asked for directly
	check "the mounting user looks the link up without reading it" test -L "$MNT/dir/link"
	check_fails "the other account cannot read the link after that" "Permission denied" as_other $READ_LINK "$MNT/dir/link"
	# once the mounting user has listed and read, the kernel knows the entries and asks the volume for less
	check "the mounting user lists the volume" ls -l "$MNT" "$MNT/dir"
	check "the mounting user reads a file" test "$(cat "$MNT/fixture.txt")" = fixture
	check_fails "the other account cannot list the volume after that" "Permission denied" as_other ls "$MNT"
	check_fails "it cannot read the file" "Permission denied" as_other cat "$MNT/fixture.txt"
	# FSKit passes on only the first open of a file to a volume that negotiates the kernel's caching, which revoking files changed outside needs
	check "it reads a file the mounting user holds open" holding_open "$MNT/held.txt" as_other cat "$MNT/held.txt"
	# a mode the file cannot have under any umask: one it already has would not reach the volume
	check_fails "it cannot change the file's mode" "Permission denied" as_other chmod 700 "$MNT/fixture.txt"
	check_fails "it cannot rename the file" "Permission denied" as_other mv "$MNT/fixture.txt" "$MNT/renamed.txt"
	# for a refused account, macOS reports the removal of an entry the kernel knows as a success and never asks the volume. Only the outcome counts.
	as_other rm -f "$MNT/fixture.txt" > /dev/null 2>&1
	check "the backing directory holds what it held" test "$(entries "$BACKING")" = $'dir\nfixture.txt\nheld.txt'
	check "the file in its directory is still there" test "$(cat "$BACKING/dir/inner.txt")" = inner
	check "the mounting user creates a file" echo_to mine "$MNT/mine.txt"
	check "the mounting user removes it" rm "$MNT/mine.txt"
	unmount_volume "$SCENARIO" "$MNT"
}

# Changes the backing store while the volume is mounted, against the rule for fixtures, as a sync client does. A plain directory is changed in place, except the file a writer holds, which is replaced through a rename. In the directory fresh and in the root, a file is created and one removed. A vault is changed by replacing a file's ciphertext through a rename, and by adding or removing a ciphertext. On both, a file's modification time, in a vault its ciphertext's, is moved by less than a microsecond, as iCloud Drive moves it when it downloads a file again. A change to the names in a directory makes the volume drop the names macOS cached in it. macOS does so from 27.2.1 on, and in the root from 27.3 on, so the checks of what a name created or removed outside shows run only on those releases. The checks that the volume's own creates, links, removals and renames keep the names cached run on every release. Only on those releases could a wrong invalidation fail them.
outside() {
	local name names=(event listed read write nudged removed held writer vanishes appears root-gone fresh/vanishes fresh/appears window/gone window/gone2 window/gone3 window/victim window/moved)
	mkdir "$BACKING/fresh" "$BACKING/window"
	for name in ${names:#*appears} truncated; do
		print -n "version two, which is longer" > "$BACKING/$name.txt"
	done
	own_directories "$BACKING"
	outside_rounds plain "$BACKING"
	BACKING="$SCENARIO_DIR/vault"
	mkdir "$BACKING"
	prepare_vault_versions $names || return 0
	# appears.txt and fresh/appears.txt are created outside by putting their kept ciphertexts back
	remove_outside vault appears.txt
	remove_outside vault fresh/appears.txt
	mount_volume "$SCENARIO-prepare-3" vault rw "$BACKING" "$MNT" || return 0
	check "the vault holds the directories for the volume's own changes" own_directories "$MNT"
	unmount_volume "$SCENARIO-prepare-3" "$MNT"
	outside_rounds vault "$BACKING"
}

# the directories in which the volume makes one change each, each holding a file named after it that macOS keeps cached
OWN_DIRECTORIES=(own-create own-link own-remove own-rename own-from own-to)

# own_directories <directory>: creates the directories of OWN_DIRECTORIES in it, with the files the changes act on, and primed-root in it
own_directories() {
	local directory
	for directory in $OWN_DIRECTORIES; do
		mkdir "$1/$directory" && : > "$1/$directory/primed-$directory" || return 1
	done
	: > "$1/primed-root" && : > "$1/own-remove/gone.txt" && : > "$1/own-rename/a.txt" && : > "$1/own-from/moved.txt"
}

# own_name_changes <mount point>: creates a file, a link, removes a file, renames a file within its directory and moves one to another, each in a directory of its own, and creates a file in the root
own_name_changes() {
	echo_to created "$1/own-root.txt" && echo_to created "$1/own-create/created.txt" && ln -s primed-own-link "$1/own-link/link" && rm "$1/own-remove/gone.txt" && mv "$1/own-rename/a.txt" "$1/own-rename/b.txt" && mv "$1/own-from/moved.txt" "$1/own-to/moved.txt"
}

# stat_primed <mount point>: stats the file named after each directory of OWN_DIRECTORIES, and primed-root in the root
stat_primed() {
	local directory
	stat "$1/primed-root" > /dev/null || return 1
	for directory in $OWN_DIRECTORIES; do
		stat "$1/$directory/primed-$directory" > /dev/null || return 1
	done
}

# keeps_cached <directory, empty for the root> <first mark> <second mark>: the program's log shows no lookup of primed-<directory> in that directory, or of primed-root in the root, between the marks
keeps_cached() {
	local node=2 count
	if [[ -n "$1" ]]; then
		node="$(node_of "$1" Lookup)"
		if [[ -z "$node" ]]; then
			print -r -- "the log shows no lookup of $1"
			return 1
		fi
	fi
	count="$(requests_between "$2" "$3" "LookupRequest[parentId=$node, name=primed-${1:-root}]")" || return 1
	if [[ "$count" != 0 ]]; then
		print -r -- "${count:-the log shows no marks}"
		return 1
	fi
}

# appear_and_vanish <plain|vault> <directory, empty for the root> <whether macOS drops the names cached there> <the first release seen to drop them>: creates a name outside after a stat found it missing, and removes one outside after a stat found it. Checks what stat shows then only where macOS drops the names cached there, and that a CHANGES response named the directory everywhere.
appear_and_vanish() {
	local kind="$1" prefix="${2:+$2/}" where="${2:-the root}" node=2
	integer offset
	check_fails "$kind: stat looks up ${prefix}appears.txt while it is missing" "No such file or directory" stat "$MNT/${prefix}appears.txt"
	check "$kind: stat looks up ${prefix}vanishes.txt" stat "$MNT/${prefix}vanishes.txt"
	if [[ -n "$2" ]]; then
		request sync "$SCENARIO"
		node="$(node_of "$2" Lookup)"
		check "$kind: the program's log shows $2 looked up" test -n "$node"
	fi
	offset=$(wc -c < "$PROGRAM_LOG")
	change_outside "$kind" "${prefix}appears.txt"
	if (( $3 )); then
		check "$kind: stat finds a name created outside in $where after it was looked up while missing, within 3 s" found_within "$MNT/${prefix}appears.txt" 3
		check "$kind: and cat reads it" content_is "$MNT/${prefix}appears.txt" "version one"
	fi
	check "$kind: a CHANGES response named $where" await_changes_reported "$node" $offset
	# lets the invalidation for the creation finish, which would otherwise show the removal as well and prove nothing
	sleep 1
	check "$kind: stat looks up ${prefix}vanishes.txt again" stat "$MNT/${prefix}vanishes.txt"
	remove_outside "$kind" "${prefix}vanishes.txt"
	if (( $3 )); then
		check "$kind: stat of a file removed outside in $where fails with No such file or directory within 3 s" gone_within "$MNT/${prefix}vanishes.txt" 3
	else
		print -r -- "        macOS $(sw_vers -productVersion) is older than $4, the first release seen to drop the names cached in ${${2:+a directory}:-the root}, so what names created or removed outside there show is not checked"
	fi
}

# refused_once <start> <PID> ...: FSKit refused at most one cache state of the extension processes with kIOReturnBadArgument since the start. macOS 27.2.1 refuses every one for the root, and the extension stops tracking the root after the first. The PIDs include every process the mount started, since the first mount after the test host app was installed can start an idle one beside its own.
refused_once() {
	local start="$1" output
	integer count
	shift
	output="$(/usr/bin/log show --style compact --start "$start" --predicate "processID IN {${(j:, :)@}} AND composedMessage CONTAINS \"setCacheStateWithLiveFH failed with status -536870206\"")" || return 1
	count=${#${(M)${(f)output}:#*status -536870206*}}
	if (( count > 1 )); then
		print -r -- "FSKit refused $count cache states"
		return 1
	fi
}

# outside_rounds <plain|vault> <backing directory>
outside_rounds() {
	local kind="$1" sig="$SCENARIO_DIR/sig-$1" node kept read written nudged early start
	local -a before pids
	integer offset holder from
	mkdir -p "$sig"
	start="$(date '+%Y-%m-%d %H:%M:%S')"
	before=($(extension_pids))
	mount_volume "$SCENARIO-$kind" "$kind" rw "$2" "$MNT" || return 0
	pids=($(extension_pids))
	pids=(${pids:|before})
	cat "$MNT/event.txt" > /dev/null
	request sync "$SCENARIO"
	node="$(node_of event.txt Lookup)"
	check "$kind: the program's log shows event.txt looked up" test -n "$node"
	offset=$(wc -c < "$PROGRAM_LOG")
	change_outside "$kind" event.txt
	check "$kind: stat shows a change made outside within 3 s" shows_size_within "$MNT/event.txt" 11 3
	check "$kind: a CHANGES response named the file with its new size" changes_reported "$node" $offset 11
	check "$kind: cat then shows the new content" content_is "$MNT/event.txt" "version one"
	appear_and_vanish "$kind" fresh $DIRECTORY_PURGE 27.2.1
	appear_and_vanish "$kind" "" $ROOT_PURGE 27.3
	holder_read "$MNT/held.txt" "$sig"
	holder=$!
	await_file "$sig/ready" || return 0
	request sync "$SCENARIO"
	node="$(node_of held.txt Lookup)"
	check "$kind: the program's log shows held.txt looked up" test -n "$node"
	offset=$(wc -c < "$PROGRAM_LOG")
	change_outside "$kind" held.txt
	check "$kind: a CHANGES response names a file a process holds open, with its new size" await_changes_reported "$node" $offset 11
	# BridgeSession traces the response before it sends it, and FSKit answers an open from its cache until the extension has received the response and revoked the file
	sleep 0.5
	mark "held-1-$kind"
	# FSKit passes on a later open of a revoked item, one for reading as an upgrade, which the volume refuses
	check_fails "$kind: another open while it is held fails" "open: Stale NFS file handle" open_only read "$MNT/held.txt"
	check_fails "$kind: an open for writing while it is held fails" "open: Stale NFS file handle" open_only append "$MNT/held.txt"
	mark "held-2-$kind"
	check "$kind: and the server keeps the channel of the descriptor held" test "$(requests_between "held-1-$kind" "held-2-$kind" "CloseRequest[nodeId=$node,")" = 0
	: > "$sig/go1"
	await_file "$sig/reread"
	check "$kind: the descriptor it holds keeps reading" test "$(sed -n 2p "$sig/holder.out")" = "second (28): version two, which is longer"
	: > "$sig/go2"
	await_file "$sig/closed"
	stop_background $holder
	# FSKit reclaims the revoked item right after the close
	check "$kind: once it is closed, stat shows the new size" shows_size_within "$MNT/held.txt" 11 2
	check "$kind: and cat the new content" content_is "$MNT/held.txt" "version one"
	from=$(wc -c < "$PROGRAM_LOG")
	holder_write "$MNT/writer.txt" "$sig"
	holder=$!
	await_file "$sig/written" || return 0
	request sync "$SCENARIO"
	node="$(node_of writer.txt Lookup)"
	check "$kind: the program's log shows writer.txt looked up" test -n "$node"
	offset=$(wc -c < "$PROGRAM_LOG")
	change_outside "$kind" writer.txt replace
	check "$kind: a CHANGES response names a file a process holds open for writing, with its new size" await_changes_reported "$node" $offset 11
	sleep 0.5
	check_fails "$kind: another open while a writer holds it fails" "open: Stale NFS file handle" open_only read "$MNT/writer.txt"
	check_fails "$kind: an open for writing while a writer holds it fails" "open: Stale NFS file handle" open_only append "$MNT/writer.txt"
	# the server refuses the writer's cached page, which belongs to the version the replacement took the place of
	: > "$sig/go3"
	await_writer $holder
	early="$(writes_before $from "$node" writer.txt.closing)"
	# macOS also writes a dirty page out by itself now and then. An error of a write it sent before the close reaches no call of the writer
	if [[ "$early" == 0 ]]; then
		check "$kind: the close of a writer open since before a change made outside fails with Stale NFS file handle" grep -q "close: Stale NFS file handle" "$sig/writer.out"
	elif [[ "$early" != <-> ]]; then
		fail "$kind: the program's log shows which writes of writer.txt came before its close"
	fi
	check "$kind: and leaves the new size" shows_size_within "$MNT/writer.txt" 11 3
	check "$kind: and the new content" content_is "$MNT/writer.txt" "version one"
	# keeps what the stream still reports of the change apart from the volume's own changes
	sleep 1
	check "$kind: stat looks up a file in each directory the volume changes" stat_primed "$MNT"
	mark "own-dirs-1-$kind"
	check "$kind: the volume creates a file, a link, removes, renames and moves, each in a directory of its own, and creates a file in the root" own_name_changes "$MNT"
	# an invalidation that an own change caused by mistake runs only after its reply: give it time to show in the stats below
	sleep 0.5
	check "$kind: stat finds the file in each directory again" stat_primed "$MNT"
	mark "own-dirs-2-$kind"
	request sync "$SCENARIO"
	local directory
	for directory in $OWN_DIRECTORIES ""; do
		check "$kind: macOS keeps the names cached in ${directory:-the root}" keeps_cached "$directory" "own-dirs-1-$kind" "own-dirs-2-$kind"
	done
	mark "own-1-$kind"
	check "$kind: the volume writes, appends, changes a mode, renames and removes" own_changes "$MNT"
	check "$kind: ls -l lists the files" ls -l "$MNT"
	check "$kind: cat reads what the volume wrote" content_is "$MNT/own.txt" $'one\ntwo'
	mark "own-2-$kind"
	sleep 2
	mark "own-3-$kind"
	request sync "$SCENARIO"
	kept="$(node_of own.txt Create)"
	check "$kind: the program's log shows own.txt created" test -n "$kept"
	check "$kind: its own changes cause no CHANGES response" test "$(requests_between "own-1-$kind" "own-3-$kind" 'ChangesRequest[')" = 0
	check "$kind: and no forget of the file it wrote" test "$(requests_between "own-1-$kind" "own-3-$kind" "ForgetRequest[nodeId=$kept,")" = 0
	check "$kind: a second open for writing succeeds" append_to three "$MNT/own.txt"
	# FSKit passes on an open for writing of an item open for reading
	check "$kind: an open for writing while a reader holds the file succeeds" holding_open "$MNT/own.txt" append_to four "$MNT/own.txt"
	check "$kind: and the file holds every line written" content_is "$MNT/own.txt" $'one\ntwo\nthree\nfour'
	if (( ${#pids} )); then
		check "$kind: FSKit refused at most one cache state of the root" refused_once "$start" $pids
	else
		fail "$kind: the mount started an extension process" "the extension processes are the ones from before the mount"
	fi
	unmount_volume "$SCENARIO-$kind" "$MNT"
	mount_volume "$SCENARIO-$kind-nosource" "$kind" rw "$2" "$MNT" nosource || return 0
	check "$kind: stat looks the files up" stat "$MNT/listed.txt" "$MNT/read.txt" "$MNT/write.txt" "$MNT/nudged.txt" "$MNT/removed.txt" "$MNT/root-gone.txt" "$MNT/window/gone.txt"
	if (( ROOT_PURGE )); then
		remove_outside "$kind" root-gone.txt
		check "$kind: the volume creates a file in the root right after a file there was removed outside" echo_to created "$MNT/root-created.txt"
		check "$kind: without a source of changes, stat of the file removed outside in the root then fails with No such file or directory" gone_within "$MNT/root-gone.txt" 1
	fi
	if (( DIRECTORY_PURGE )); then
		# the reply of each change carries the folder's record from before the change, which shows the removal. The invalidation runs once the change has replied.
		remove_outside "$kind" window/gone.txt
		check "$kind: the volume creates a file in a folder right after a file there was removed outside" echo_to created "$MNT/window/created.txt"
		check "$kind: without a source of changes, stat of the removed file then fails with No such file or directory" gone_within "$MNT/window/gone.txt" 1
		# looked up again, since the invalidation dropped every name in the folder
		check "$kind: stat looks up window/gone2.txt" stat "$MNT/window/gone2.txt"
		remove_outside "$kind" window/gone2.txt
		check "$kind: the volume removes a file in a folder right after another file there was removed outside" rm "$MNT/window/victim.txt"
		check "$kind: and stat of the file removed outside fails with No such file or directory" gone_within "$MNT/window/gone2.txt" 1
		check "$kind: stat looks up window/gone3.txt" stat "$MNT/window/gone3.txt"
		remove_outside "$kind" window/gone3.txt
		check "$kind: the volume renames a file in a folder right after another file there was removed outside" mv "$MNT/window/moved.txt" "$MNT/window/renamed.txt"
		check "$kind: and stat of the file removed outside fails with No such file or directory" gone_within "$MNT/window/gone3.txt" 1
	fi
	request sync "$SCENARIO"
	read="$(node_of read.txt Lookup)"
	written="$(node_of write.txt Lookup)"
	nudged="$(node_of nudged.txt Lookup)"
	check "$kind: the program's log shows read.txt, write.txt and nudged.txt looked up" test -n "$read" -a -n "$written" -a -n "$nudged"
	change_outside "$kind" listed.txt
	check "$kind: without a source of changes, ls -l lists a file changed outside with its new size" lists_size_of "$MNT" listed.txt 11
	# the listing's revoke runs once it has replied
	check "$kind: stat then shows it" shows_size_within "$MNT/listed.txt" 11 1
	check "$kind: and cat the new content" content_is "$MNT/listed.txt" "version one"
	change_outside "$kind" read.txt
	change_outside "$kind" write.txt
	mark "stale-1-$kind"
	check_fails "$kind: an open for reading that finds the change fails" "open: Stale NFS file handle" open_only read "$MNT/read.txt"
	mark "stale-2-$kind"
	# FSKit never closes an open that failed, so the volume closes the channel its OPEN opened, which the server would keep otherwise
	check "$kind: and closes the channel its OPEN opened" test "$(requests_between "stale-1-$kind" "stale-2-$kind" "CloseRequest[nodeId=$read,")" = 1
	check "$kind: stat then shows the new size" shows_size_within "$MNT/read.txt" 11 1
	check "$kind: and the next open the new content" content_is "$MNT/read.txt" "version one"
	mark "stale-3-$kind"
	check_fails "$kind: an open for writing that finds the change fails" "open: Stale NFS file handle" open_only append "$MNT/write.txt"
	mark "stale-4-$kind"
	check "$kind: and closes the channel its OPEN opened" test "$(requests_between "stale-3-$kind" "stale-4-$kind" "CloseRequest[nodeId=$written,")" = 1
	check "$kind: stat then shows the new size" shows_size_within "$MNT/write.txt" 11 1
	check "$kind: and the new content stays" content_is "$MNT/write.txt" "version one"
	check "$kind: the modification time of nudged.txt moves outside by 61 ns" nudge_outside "$kind" nudged.txt 61
	mark "nudge-1-$kind"
	check "$kind: an open for reading that finds the time moved by less than a microsecond succeeds" open_only read "$MNT/nudged.txt"
	mark "nudge-2-$kind"
	check "$kind: and its OPEN reached the file" test "$(requests_between "nudge-1-$kind" "nudge-2-$kind" "OpenRequest[nodeId=$nudged,")" = 1
	if [[ "$kind" == plain ]]; then
		check "$kind: cat reads truncated.txt" content_is "$MNT/truncated.txt" "version two, which is longer"
		holder_truncate "$MNT/truncated.txt" 11 "$sig"
		holder=$!
		await_file "$sig/opened" || return 0
		change_outside "$kind" truncated.txt
		: > "$sig/go"
		await_file "$sig/truncated"
		stop_background $holder
		[[ -e "$sig/truncated" ]] || return 0
		# the server refuses to truncate a file changed outside since the process opened it, and the extension revokes the file
		check "$kind: a process that truncates a file it holds to the length a change outside left gets Stale NFS file handle" grep -q "^truncate: Stale NFS file handle" "$sig/truncate.out"
		sleep 0.5
		check "$kind: cat then shows the new content" content_is "$MNT/truncated.txt" "version one"
	fi
	remove_outside "$kind" removed.txt
	check_fails "$kind: an open of a file removed outside fails" "No such file or directory" cat "$MNT/removed.txt"
	# the revoke runs once the open has failed
	sleep 0.5
	check_fails "$kind: stat then finds no file" "No such file or directory" stat "$MNT/removed.txt"
	unmount_volume "$SCENARIO-$kind-nosource" "$MNT"
}

# a writer's close that fails, since its file was changed in place while it held it. The vault refuses it when the change has another header, also with the file's time restored. The server refuses it when the change moved the file's size or time, as in the cases of the same header and of a plain directory. The volume drops the file, so that it can be opened for writing again at once, and the change stays.
conflict() {
	local sig="$SCENARIO_DIR/sig" node ciphertext
	integer holder offset
	BACKING="$SCENARIO_DIR/vault"
	mkdir -p "$BACKING" "$sig"
	prepare_vault_versions conflict other shared || return 0
	# without a source of changes, only the failed close makes the extension revoke the file. macOS sends the refused write again once the file is revoked, and the server refuses it.
	mount_volume "$SCENARIO" vault rw "$BACKING" "$MNT" nosource || return 0
	holder_write "$MNT/conflict.txt" "$sig"
	holder=$!
	await_file "$sig/written" || return 0
	node="$(node_of conflict.txt Lookup)"
	offset=$(wc -c < "$PROGRAM_LOG")
	ciphertext="$(cat "$SCENARIO_DIR/conflict.txt.ciphertext")"
	touch -r "$ciphertext" "$sig/time"
	# the ciphertext of another file, which has a header of its own. With its time restored, only the vault notices the change.
	cat "$SCENARIO_DIR/other.txt.v1" > "$ciphertext"
	touch -r "$sig/time" "$ciphertext"
	# cryptofs warns as it refuses to save, and the server answers the write-back and the close with EIO
	EXPECTED_WARNING="Refusing to save"
	EXPECTED_FAILURE="WRITE returns EIO.|CLOSE returns EIO."
	: > "$sig/go3"
	await_writer $holder
	check "a writer's close that the vault refuses fails" grep -q "close: Input/output error" "$sig/writer.out"
	check "the volume then forgets the file" forgotten_within "$node" $offset 2
	check "the file is then opened for writing at once" append_to appended "$MNT/conflict.txt"
	check "and holds the version written outside and what was appended" content_is "$MNT/conflict.txt" "version oneappended"
	sig="$SCENARIO_DIR/sig-shared"
	mkdir -p "$sig"
	holder_write "$MNT/shared.txt" "$sig"
	holder=$!
	await_file "$sig/written" || return 0
	# the ciphertext of the file's other version, which shares its header, as an edit in place on another device leaves it
	cat "$SCENARIO_DIR/shared.txt.v1" > "$(cat "$SCENARIO_DIR/shared.txt.ciphertext")"
	: > "$sig/go3"
	await_writer $holder
	check "the close of a writer whose file was changed in place to a version of the same header fails with Stale NFS file handle" grep -q "close: Stale NFS file handle" "$sig/writer.out"
	unmount_volume "$SCENARIO" "$MNT"
	mount_volume "$SCENARIO-again" vault rw "$BACKING" "$MNT" || return 0
	check "and the vault holds that version, without what the writer wrote" content_is "$MNT/shared.txt" "version one"
	unmount_volume "$SCENARIO-again" "$MNT"
	BACKING="$SCENARIO_DIR/plain"
	mkdir -p "$BACKING"
	print -n "version two, which is longer" > "$BACKING/inplace.txt"
	mount_volume "$SCENARIO-plain" plain rw "$BACKING" "$MNT" nosource || return 0
	sig="$SCENARIO_DIR/sig-plain"
	mkdir -p "$sig"
	holder_write "$MNT/inplace.txt" "$sig"
	holder=$!
	await_file "$sig/written" || return 0
	print -n "version one" > "$BACKING/inplace.txt"
	: > "$sig/go3"
	await_writer $holder
	check "plain: the close of a writer whose file was changed in place fails with Stale NFS file handle" grep -q "close: Stale NFS file handle" "$sig/writer.out"
	unmount_volume "$SCENARIO-plain" "$MNT"
	check "plain: and after the unmount the file holds the change, without what the writer wrote" content_is "$BACKING/inplace.txt" "version one"
}

# a writable channel whose close fails, although nothing was written through it: the volume drops the file, so that it can be opened for writing again at once
failclose() {
	local node
	integer offset
	BACKING="$SCENARIO_DIR/plain"
	mkdir -p "$BACKING"
	print -n "content" > "$BACKING/failclose.txt"
	# the server fails the close of the first channel it opens on the file. Without a source of changes, and with nothing written that macOS could send again for the server to refuse, only the failed close makes the extension revoke the file.
	mount_volume "$SCENARIO" plain rw "$BACKING" "$MNT" failclose || return 0
	check "the file is looked up" stat "$MNT/failclose.txt"
	node="$(node_of failclose.txt Lookup)"
	offset=$(wc -c < "$PROGRAM_LOG")
	EXPECTED_FAILURE="CLOSE returns EIO."
	check "a file whose close fails is opened for writing and closed" open_only append "$MNT/failclose.txt"
	check "the volume then forgets the file, with no request of it refused before" forgotten_within "$node" $offset 2 alone
	check "the file is then opened for writing at once" append_to appended "$MNT/failclose.txt"
	check "and holds its content and what was appended" content_is "$MNT/failclose.txt" "contentappended"
	unmount_volume "$SCENARIO" "$MNT"
}

# change_outside <plain|vault> <name> [replace]: replaces the content of a file with "version one", or creates the file with it. In a plain directory it writes in place, or through a rename with replace. In a vault it renames the ciphertext of that version, which prepare_vault_versions kept, into place.
change_outside() {
	local ciphertext
	if [[ "$1" == plain && -n "${3:-}" ]]; then
		print -n "version one" > "$SCENARIO_DIR/replacement" && mv "$SCENARIO_DIR/replacement" "$BACKING/$2"
	elif [[ "$1" == plain ]]; then
		print -n "version one" > "$BACKING/$2"
	else
		ciphertext="$(cat "$SCENARIO_DIR/$2.ciphertext")" || return 1
		cp "$SCENARIO_DIR/$2.v1" "${ciphertext:h}/.tmp" && touch "${ciphertext:h}/.tmp" && mv "${ciphertext:h}/.tmp" "$ciphertext"
	fi
}

# nudge_outside <plain|vault> <name> <nanoseconds>: moves the modification time of a file, in a vault that of its ciphertext, by the nanoseconds, and fails unless the file then has that time
nudge_outside() {
	local file time moved
	if [[ "$1" == plain ]]; then
		file="$BACKING/$2"
	else
		file="$(cat "$SCENARIO_DIR/$2.ciphertext")" || return 1
	fi
	time="$(stat -f %Fm "$file")" || return 1
	[[ "$time" == <->.<-> && ${#${time#*.}} == 9 ]] || return 1
	moved=$(( ${time/./} + $3 ))
	touch -m -d "$(date -u -r $(( moved / 1000000000 )) +%Y-%m-%dT%H:%M:%S).$(printf %09d $(( moved % 1000000000 )))Z" "$file" || return 1
	time="$(stat -f %Fm "$file")" || return 1
	[[ "${time/./}" == "$moved" ]]
}

remove_outside() {
	if [[ "$1" == plain ]]; then
		/bin/rm "$BACKING/$2"
	else
		/bin/rm "$(cat "$SCENARIO_DIR/$2.ciphertext")"
	fi
}

# prepare_vault_versions <name> ...: creates a vault in the backing directory with a file for each name, holding "version two, which is longer", and keeps the ciphertext of "version one" of each in the scenario's directory. A name may lead through a directory. Records a failure itself.
prepare_vault_versions() {
	local name before after ciphertext
	mount_volume "$SCENARIO-prepare-1" vault rw "$BACKING" "$MNT" || return 1
	# ahead of the files, since a directory adds ciphertexts of its own
	for name in "$@"; do
		if [[ "$name" == */* ]] && ! mkdir -p "$MNT/${name:h}" "$SCENARIO_DIR/${name:h}"; then
			fail "the vault holds the directory of $name.txt"
			unmount_volume "$SCENARIO-prepare-1" "$MNT"
			return 1
		fi
	done
	for name in "$@"; do
		ciphertext=""
		if before="$(/usr/bin/find "$BACKING/d" -name '*.c9r' -type f | sort)" && print -n "version one" > "$MNT/$name.txt" && after="$(/usr/bin/find "$BACKING/d" -name '*.c9r' -type f | sort)"; then
			ciphertext="$(comm -13 <(print -r -- "$before") <(print -r -- "$after"))"
		fi
		if [[ -z "$ciphertext" || "$ciphertext" == *$'\n'* ]]; then
			fail "the vault holds one ciphertext of $name.txt" "new ciphertexts: ${ciphertext:-none}"
			unmount_volume "$SCENARIO-prepare-1" "$MNT"
			return 1
		fi
		print -r -- "$ciphertext" > "$SCENARIO_DIR/$name.txt.ciphertext"
	done
	unmount_volume "$SCENARIO-prepare-1" "$MNT"
	for name in "$@"; do
		if ! cp -p "$(cat "$SCENARIO_DIR/$name.txt.ciphertext")" "$SCENARIO_DIR/$name.txt.v1"; then
			fail "the ciphertext of $name.txt is kept"
			return 1
		fi
	done
	mount_volume "$SCENARIO-prepare-2" vault rw "$BACKING" "$MNT" || return 1
	for name in "$@"; do
		if ! print -n "version two, which is longer" > "$MNT/$name.txt"; then
			fail "$name.txt is written over in the vault"
			unmount_volume "$SCENARIO-prepare-2" "$MNT"
			return 1
		fi
	done
	unmount_volume "$SCENARIO-prepare-2" "$MNT"
}

# shows_size_within <file> <size> <seconds>: polls stat until it reports the size, at least once
shows_size_within() {
	local size
	integer polls=$(( $3 * 10 ))
	while true; do
		size="$(stat -f %z "$1")" || return 1
		[[ "$size" == "$2" ]] && return 0
		(( polls-- > 0 )) || break
		sleep 0.1
	done
	print -r -- "stat reports $size bytes"
	return 1
}

# found_within <file> <seconds>: polls stat until it finds the file, at least once
found_within() {
	local output
	integer polls=$(( $2 * 10 ))
	until output="$(stat -f %z "$1" 2>&1)"; do
		if (( polls-- <= 0 )); then
			print -r -- "$output"
			return 1
		fi
		sleep 0.1
	done
}

# gone_within <file> <seconds>: polls stat until it reports that the file does not exist, at least once
gone_within() {
	local output
	integer polls=$(( $2 * 10 ))
	while output="$(stat -f %z "$1" 2>&1)"; do
		if (( polls-- <= 0 )); then
			print -r -- "stat reports $output bytes"
			return 1
		fi
		sleep 0.1
	done
	if [[ "$output" != *"No such file or directory"* ]]; then
		print -r -- "$output"
		return 1
	fi
}

content_is() {
	local content
	content="$(cat "$1")" || return 1
	if [[ "$content" != "$2" ]]; then
		print -r -- "cat printed: $content"
		return 1
	fi
}

# lists_size_of <directory> <name> <size>: ls -l lists the entry with that size
lists_size_of() {
	local listing size
	listing="$(ls -l "$1")" || return 1
	size="$(print -r -- "$listing" | awk -v name="$2" '$NF == name { print $5 }')"
	[[ "$size" == "$3" ]]
}

# mark <name>: looks up a missing name, which marks a point in the program's log
mark() {
	/usr/bin/perl -e 'lstat($ARGV[0])' "$MNT/$1"
}

# changes_reported <node id> <log offset> [<size>]: BridgeSession traced, after the offset in the program's log, a CHANGES response with a record of the node, of that size if one is given. Node ids repeat across sessions, and every sweep names every held file.
changes_reported() {
	LC_ALL=C grep -q -E "ChangesResponse\[attributes=\[.*${3:+size=$3, }nodeId=$1," <(tail -c +$(( $2 + 1 )) "$PROGRAM_LOG")
}

# await_changes_reported <node id> <log offset> [<size>]
await_changes_reported() {
	local attempt
	for attempt in {1..30}; do
		changes_reported "$@" && return 0
		sleep 0.1
	done
	return 1
}

await_file() {
	local attempt
	for attempt in {1..100}; do
		[[ -e "$1" ]] && return 0
		sleep 0.1
	done
	fail "${1:t} appears" "a background process did not get there"
	return 1
}

# holder_read <file> <signal directory>: holds the file open in the background, reads it, reads it again through the same descriptor once go1 exists, and closes it once go2 exists. Writes what it read to holder.out.
holder_read() {
	/usr/bin/perl - "$1" "$2" > "$2/holder.out" 2>&1 <<'PERL' &
$| = 1;
my ($f, $d) = @ARGV;
sub touch { open(my $s, ">", "$d/$_[0]") or die; close $s }
sub await { select(undef, undef, undef, 0.1) until -e "$d/$_[0]" }
open(my $h, "<", $f) or die "open: $!";
my $n = sysread($h, my $b, 100); print "first ($n): $b\n";
touch("ready"); await("go1");
sysseek($h, 0, 0); $n = sysread($h, $b, 100); print "second (", defined $n ? $n : "error $!", "): $b\n";
touch("reread"); await("go2");
close($h) or print "close: $!\n"; touch("closed");
PERL
	BACKGROUND_PIDS+=($!)
}

# holder_write <file> <signal directory>: opens the file for writing in the background, overwrites its start, and closes it once go3 exists, looking up <file>.closing just before
holder_write() {
	/usr/bin/perl - "$1" "$2" > "$2/writer.out" 2>&1 <<'PERL' &
use Fcntl;
my ($f, $d) = @ARGV;
sub touch { open(my $s, ">", "$d/$_[0]") or die; close $s }
sysopen(my $h, $f, O_WRONLY) or die "open: $!";
syswrite($h, "WRITER") == 6 or die "write: $!";
touch("written"); select(undef, undef, undef, 0.1) until -e "$d/go3";
# marks the log of the program just before the close
lstat("$f.closing");
close($h) or die "close: $!";
PERL
	BACKGROUND_PIDS+=($!)
}

# holder_truncate <file> <size> <signal directory>: opens the file for writing in the background, creates "opened" in the signal directory, waits for "go" there, truncates the file through its descriptor to the size, closes it and creates "truncated". Prints its errors to truncate.out there.
holder_truncate() {
	/usr/bin/perl - "$1" "$2" "$3" > "$3/truncate.out" 2>&1 <<'PERL' &
$| = 1;
my ($f, $size, $d) = @ARGV;
sub touch { open(my $s, ">", "$d/$_[0]") or die; close $s }
sub await { select(undef, undef, undef, 0.1) until -e "$d/$_[0]" }
open(my $h, "+<", $f) or die "open: $!";
touch("opened"); await("go");
truncate($h, $size) or print "truncate: $!\n";
close($h) or print "close: $!\n";
touch("truncated");
PERL
	BACKGROUND_PIDS+=($!)
}

# stop_background <pid>: stops a background process if it still runs, so that it holds nothing open on the volume, and takes it off the list that the cleanup stops
stop_background() {
	kill $1 2> /dev/null
	BACKGROUND_PIDS=(${BACKGROUND_PIDS:#$1})
}

# await_writer <pid>: waits up to 10 s for a writer that holder_write started to end, and stops it
await_writer() {
	local attempt
	for attempt in {1..100}; do
		kill -0 $1 2> /dev/null || break
		sleep 0.1
	done
	stop_background $1
}

# own_changes <directory>: writes, appends, changes the mode to one the file cannot have been created with under any umask, renames and removes
own_changes() {
	echo_to one "$1/own.txt" && append_to two "$1/own.txt" && chmod 700 "$1/own.txt" && echo_to temporary "$1/temporary.txt" && mv "$1/temporary.txt" "$1/moved.txt" && rm "$1/moved.txt"
}

# --- run ---

# cleanup [<exit status>]: runs once, however the script ends. Every phase runs whether or not the earlier ones succeeded.
cleanup() {
	integer exit_status=${1:-$?}
	local mount_point
	set +e
	if (( CLEANED_UP )); then
		return
	fi
	CLEANED_UP=1
	trap '' HUP INT TERM
	# a process that holds a file open would make the program's unmount fail
	if (( ${#BACKGROUND_PIDS} )); then
		kill $BACKGROUND_PIDS 2> /dev/null
	fi
	if [[ -n "$PROGRAM_PID" ]]; then
		print -u3 quit 2> /dev/null
		exec 3>&-
		if ! await_exit; then
			# the script runs without job control, so the Maven JVM and the program's JVM share its process group and cannot be stopped as a group
			kill -9 $(process_tree "$PROGRAM_PID") 2> /dev/null
		fi
		wait "$PROGRAM_PID" 2> /dev/null
	fi
	own_mount_points | while IFS= read -r mount_point; do
		/sbin/umount -f "$mount_point"
	done
	# with it go the manifest directories the program could no longer delete
	rm -rf "$JVM_TMP"
	# a directory that may not be read cannot be removed
	chmod -R u+rwX "$WORK_DIR" 2> /dev/null
	if (( ${#FAILED} == 0 )) && [[ -z "$(own_mount_points)" ]]; then
		rm -rf "$WORK_DIR"
	else
		echo "Work directory with the JVM's log: $WORK_DIR"
	fi
	exit $exit_status
}

# A start-up command that fails ends the script with status 2. Left to errexit, it would end it with 1, the status of failed checks.
# below a symbolic link, so the mount points differ from the paths the mount table names
WORK_DIR="$(mktemp -d /tmp/fskit-smoke.XXXXXX)" || exit 2
PROGRAM_LOG="$WORK_DIR/jvm.log"
PROGRAM_OUT="$WORK_DIR/maven.out"
PROGRAM_STDIN="$WORK_DIR/program.stdin"
# the provider creates its manifest directories in the JVM's temp directory
JVM_TMP="$WORK_DIR/jvm-tmp"
trap cleanup EXIT
# a signal would end the script without running the EXIT trap.
# The signal traps clean up themselves: when Ctrl-C in a terminal also ends a command substitution the script is waiting for inside nested functions, zsh 5.9 runs the INT trap, but not the EXIT trap after its `exit`.
trap 'cleanup 129' HUP
trap 'cleanup 130' INT
trap 'cleanup 143' TERM
# so would a write to a program that is gone
trap '' PIPE

# the JVM's temp directory and the command FIFO stay the script's alone, also once a scenario lets another account into the work directory
mkdir -m 700 "$JVM_TMP" || exit 2
mkfifo -m 600 "$PROGRAM_STDIN" || exit 2
: > "$PROGRAM_LOG" || exit 2
echo "==> Starting SmokeMountMain"
# the program writes its log and its replies to standard error
(cd "$REPO_ROOT" && JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS:+$JAVA_TOOL_OPTIONS }-Djava.io.tmpdir=$JVM_TMP" ./mvnw -B -q test -Pmirror "$NATIVE_PROFILE" -Dfskit.test.fsType="$FS_TYPE_NAME" -Dmirror.mainClass=org.cryptomator.frontend.fskit.mount.SmokeMountMain < "$PROGRAM_STDIN" > "$PROGRAM_OUT" 2> "$PROGRAM_LOG") &
PROGRAM_PID=$!
exec 3> "$PROGRAM_STDIN" || exit 2
if ! await_reply 120; then
	echo "error: SmokeMountMain did not start:" >&2
	cat "$PROGRAM_OUT" "$PROGRAM_LOG" >&2
	exit 2
fi

# from here on, a failed command is at most a failed check. Inside a function, zsh would also end the script on it without running the EXIT trap.
set +e
for SCENARIO in $SELECTED; do
	echo "==> $SCENARIO"
	SCENARIO_DIR="$WORK_DIR/$SCENARIO"
	BACKING="$SCENARIO_DIR/backing"
	MNT="$SCENARIO_DIR/mnt"
	mkdir -p "$BACKING"
	"$SCENARIO"
	request sync "$SCENARIO"
	scan_log "$REPLY_END"
done

echo "==> shutdown"
SCENARIO=shutdown
request quit
if await_exit && wait "$PROGRAM_PID"; then
	pass "the program exits without a failure"
else
	fail "the program exits without a failure"
fi
scan_log "$(stat -f %z "$PROGRAM_LOG")"
finish
