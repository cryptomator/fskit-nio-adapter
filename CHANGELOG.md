# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased](https://github.com/cryptomator/fskit-nio-adapter/compare/0.6.0...HEAD)

No changes yet.


## [0.6.0](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.6.0) - 2026-12-03
### Changed
* What a process writes to a file it has open in a plain directory is no longer saved once the file or its folder is renamed, moved or removed outside the volume, as a sync client does, since someone may have changed the file at its new place. The process's `fsync` or `close` fails with "No such file or directory" instead, and while it holds the file, an `fsync` of other files on the volume fails as well. See `KNOWN_LIMITATIONS.md`

### Fixed
* A file that another process, such as a sync client, changes in the mounted `Path` shows its new size and content within about a second, where it kept its old ones as long as macOS remembered the file. Writing to such a file after the change no longer puts its old content back. An entry that such a process creates or removes in a folder shows up or disappears as well. See `KNOWN_LIMITATIONS.md` for what remains ([#1](https://github.com/cryptomator/fskit-nio-adapter/pull/1))
* A file that a sync client replaces while a process has it open for reading is no longer changed or damaged when another process writes to it or truncates it. Such a write fails with "Stale NFS file handle" until the file is closed. The process that has it open keeps reading the version it opened, where it could read parts of the new version, or get "Input/output error" in a vault. See `KNOWN_LIMITATIONS.md` for what remains
* What a process wrote to a file it has open no longer goes over a version that a sync client wrote in the meantime, in place or by replacing the file. Before, it could put parts of the old version into the new one without an error, also in a vault. Now the process's close, or its truncation of the file, fails with "Stale NFS file handle", and the new version stays as it is. See `KNOWN_LIMITATIONS.md` for what remains


## [0.5.1](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.5.1) - 2026-11-10
### Fixed
* Directory listings that several processes read at once no longer end early without an error when macOS continues one without saying which listing it means, which made `find`, `cp -R` and backup tools miss entries. macOS itself still ends such a listing early now and then, see the README's known limitations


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
* On a plain directory on a case-insensitive file system, a name that differs only in case from an entry directly inside a directory that may be searched but not read, such as `.Trashes`, is reported as absent. A rename onto that name fails with "File exists" instead of replacing the entry
* A failed mount attempt whose `mount` command does not end when killed, as one stuck in the kernel, gives up on it after 10 s, where `mount()` never returned
* A mount attempt interrupted while it waits for its killed `mount` command still removes a mount the command may have left behind


## [0.3.0](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.3.0) - 2026-10-13
### Added
* `Mount#whenTerminated()` (`WHEN_TERMINATED`, from integrations-api 1.10.0). It completes once a mount has ended for any reason: unmounted through the provider or by someone else, its extension or `fskitd` ended, or its connection failed. It does not complete before every operation still running on the mounted `Path` has returned

### Removed
* The warning and the error in the log when a volume goes away or loses its connection without an unmount through the provider, which `Mount#whenTerminated()` replaces


## [0.2.0](https://github.com/cryptomator/fskit-nio-adapter/releases/tag/0.2.0) - 2026-10-12
### Added
* Mounting without a mount point (`MOUNT_TO_SYSTEM_CHOSEN_PATH`), into a directory the system creates in `/Volumes` and names after the volume in ASCII, for an app with the entitlement `com.apple.developer.fskit.mount`
* A warning in the log when a volume goes away without an unmount through the provider, as when its extension or `fskitd` ends or someone else unmounts it. A mount point the application chose is then a plain directory again, and whatever is written to it lands on the local disk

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
