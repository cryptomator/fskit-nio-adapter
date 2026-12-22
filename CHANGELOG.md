# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased](https://github.com/cryptomator/fskit-nio-adapter/compare/0.7.1...HEAD)

No changes yet.


## [0.7.1](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.7.1) - 2026-12-22
### Fixed
* A file that a sync client replaced while macOS was looking it up no longer stays unopenable with "Stale NFS file handle" until the volume is unmounted. 0.7.0 fixed only part of these cases


## [0.7.0](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.7.0) - 2026-12-21
### Changed
* On a plain directory on a case-insensitive file system, creating a file exclusively under a name that differs only in case from an existing entry fails with "Operation not permitted", where it failed with "File exists"

### Fixed
* On a plain directory on a case-insensitive file system, saving a file under a name that differs only in case from an existing entry no longer hangs. It fails with "Operation not permitted"
* On a plain directory, a file with several hard links opens under each of its names, instead of failing with "No such file or directory" under some of them
* On a plain directory on a case-insensitive file system, a name the file system takes for that of an entry in or below a directory that may be searched but not read, such as `.Trashes`, no longer counts as that entry when the two differ in more than plain case, as `STRASSE` and `Straße` do: it is reported as absent, and a rename onto it fails with "File exists" instead of replacing the entry
* A file that is opened right after a sync client replaced it no longer stays unopenable with "Stale NFS file handle" until the volume is unmounted
* Entries that another process, such as a sync client, creates or removes directly in the vault's root show through the mount, as they do in a folder, on the macOS releases that allow it. See `KNOWN_LIMITATIONS.md` ([#3](https://github.com/cryptomator/fskit-nio-adapter/pull/3))
* The first open of a file that iCloud Drive had evicted and downloaded again no longer fails with "Stale NFS file handle", and writing to such a file is no longer refused ([cryptomator/cryptomator#4455](https://github.com/cryptomator/cryptomator/issues/4455), [#2](https://github.com/cryptomator/fskit-nio-adapter/pull/2))


## [0.6.0](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.6.0) - 2026-12-03
### Changed
* A process's writes to a file it holds in a plain directory are no longer saved once the file or its folder is renamed, moved or removed outside the volume, as a sync client does: its `fsync` or `close` fails with "No such file or directory". While it holds such a file, an `fsync` of other files on the volume fails as well

### Fixed
* Changes that another process, such as a sync client, makes in the mounted `Path` show through the mount: a file's new size and content, and entries created or removed in a folder. Writing to a changed file no longer puts its old content back ([#1](https://github.com/cryptomator/fskit-nio-adapter/pull/1))
* A file that a sync client replaces while a process has it open for reading is no longer damaged when another process writes to it or truncates it: the write fails with "Stale NFS file handle", and the reader keeps reading the version it opened
* What a process wrote to a file it holds no longer goes over a version a sync client wrote in the meantime, also in a vault: the process's close or truncation fails with "Stale NFS file handle", and the new version stays. See `KNOWN_LIMITATIONS.md` for what changes made outside the volume still do


## [0.5.1](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.5.1) - 2026-11-10
### Fixed
* Directory listings that several processes read at once no longer end early without an error, which made `find`, `cp -R` and backup tools miss entries. See `KNOWN_LIMITATIONS.md` for what remains


## [0.5.0](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.5.0) - 2026-11-10
### Changed
* A volume lists the entries of a directory sorted by name, where it listed them in the order of the backing store

### Fixed
* Directory listings no longer end early without an error while other directories are listed or the directory changes, which made `find`, `cp -R` and backup tools miss entries ([cryptomator/cryptomator#4390](https://github.com/cryptomator/cryptomator/issues/4390))


## [0.4.0](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.4.0) - 2026-10-14
### Added
* `org.cryptomator.frontend.fskit.mount.ExtensionSwitchedOffException`, the `MountFailedException` that `mount()` throws while the FSKit extension is switched off, so that an app can tell this failure apart by the exception's class name. Its message is unchanged


## [0.3.1](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.3.1) - 2026-10-14
### Fixed
* On a plain directory on a case-insensitive file system, a name that differs only in case from an entry in a directory that may be searched but not read, such as `.Trashes`, no longer counts as that entry: it is reported as absent, and a rename onto it fails with "File exists" instead of replacing the entry
* `mount()` no longer hangs when a failed attempt's `mount` command does not end when killed, as one stuck in the kernel
* A mount attempt interrupted while it waits for its killed `mount` command still removes a mount the command may have left behind


## [0.3.0](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.3.0) - 2026-10-13
### Added
* `Mount#whenTerminated()` (`WHEN_TERMINATED`, from integrations-api 1.10.0), which completes once a mount has ended for any reason, also when someone else unmounted it, its extension or `fskitd` ended or its connection failed, and every operation still running on the mounted `Path` has returned

### Removed
* The warning and the error in the log when a volume goes away or loses its connection without an unmount through the provider, which `Mount#whenTerminated()` replaces


## [0.2.0](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.2.0) - 2026-10-12
### Added
* Mounting without a mount point (`MOUNT_TO_SYSTEM_CHOSEN_PATH`), into a directory the system creates in `/Volumes` and names after the volume in ASCII, for an app with the entitlement `com.apple.developer.fskit.mount`
* A warning in the log when a volume goes away without an unmount through the provider, as when its extension or `fskitd` ends or someone else unmounts it

### Changed
* The extension in the `appex` zip carries the release version as its `CFBundleVersion` as well, where it had `1`

### Fixed
* A mount fails instead of returning a volume that serves nothing when the extension disconnects again right after connecting
* A listing of mounts or a `umount` that does not finish within its timeout is ended, and a listing that never closes its output no longer blocks mounting or unmounting for good


## [0.1.0](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.1.0) - 2026-10-08
### Added
* Mount provider `FSKit (Experimental)` for macOS 27 and later, which exposes a `java.nio.file.Path` as an FSKit volume
* FSKit file system extension that forwards file system operations to the mounting JVM, and a stand-in host app that embeds it for local testing
* The extension, unsigned, as a zip with the classifier `appex` next to the jar, for apps to embed and sign
* Within an app, the provider is offered only if the app embeds the extension, and a mount with the extension switched off opens System Settings at File System Extensions and asks to switch it on
