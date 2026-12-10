# Known limitations

What you notice when you use a vault that Cryptomator mounts through FSKit. Where the same vault was compared through macFUSE, an entry says how macFUSE behaved. The edge cases list where the volume differs from a local disk, and which of them the same vault shows through macFUSE as well. The last section is for apps that mount a plain directory. Observed on macOS 27.0.1, 27.2 and 27.2.1 with JDK 26.

## What you will notice

- **The volume needs macOS 27 or later on Apple silicon.** macOS installs the file system extension switched off, and an update can switch it off again. It is switched on in System Settings > General > Login Items & Extensions > File System Extensions.
- **Changes from a sync client show after about a second.** Through macFUSE they showed at once. A Finder window open on the folder shows them only once it is opened again.
- **Changes directly in the vault's root can stay hidden.** A file removed there by a sync client keeps showing until something opens it. A name that was looked up before a sync client created it stays missing until macOS drops it from its cache. On macOS 27.0.x this holds in every folder. 27.1 and 27.2 were not checked.
- **"Stale NFS file handle" while a file is open.** When a sync client changes a file that an app holds open, the app keeps reading the version it opened. Meanwhile, another open of the file, a write to it or a truncation can fail with "Stale NFS file handle". An open that is the first to find the file changed fails the same way, and the next one shows the new version. Once the app has closed the file, the next access shows the new version.
- **Many small files are slower.** On a vault, creating 5,000 files takes five times as long as through macFUSE, a first `ls -l` of them four and a half times, removing them four times and reading them three times. macOS sends more requests than an operation needs, and each one makes a round trip through the extension. Large files are read at least as fast: on a vault, two parallel readers of 512 MiB each take 0.58 s, against 0.74 s through macFUSE.
- **Extended attributes are dropped.** A file copied or saved into the vault loses its Finder tags and its resource fork. It also loses its quarantine flag, so macOS no longer checks a downloaded file before it opens it. Through macFUSE, `xattr -w` and `cp` report that the attribute could not be set. Here they succeed, and the attribute is gone.

## Risks to your data

- **Another account on your Mac can read files you hold open.** Another account gets "Permission denied", but root does not, and an account that can reach the mount point is not kept from everything. It can read a file you hold open, and write to one you hold open for writing. It sees the attributes of entries you have accessed, the targets of symbolic links you have read, listed with `ls -l` or followed, and, through FSEvents, the paths of changes. To avoid this, put the mount point below a folder only you can enter. A volume in `/Volumes` is reachable by every account.
- **An app's writes are lost when a sync client changes the same file.** This happens when an app holds a file open for writing and a sync client replaces or changes the file before macOS has passed the app's writes on. The sync client's version stays. The app's close then fails with "Stale NFS file handle". When macOS wrote the app's data out by itself between the change and the close, the close succeeds, and nothing reports the loss. Avoid editing a file in the vault while another device may change it.
- **A change outside that keeps a file's size and modification time is missed.** The same holds on a vault, while an app holds the file, for a change in place to another size whose modification time was then set back. The old version keeps showing. An app that writes to a file changed in place this way can put the old content back over the change without an error. When the new version was encrypted with a new key, the vault refuses that save instead, and the app's close fails with "Input/output error". A sync tool that renames an entry and then restores its folder's time hides the rename the same way. Locking and unlocking the vault shows what is stored.
- **Files written after the extension stopped land outside the vault.** When the extension process dies, macOS removes the mount at once. A mount point outside `/Volumes` is an ordinary folder again, and whatever an app writes there afterwards is stored in that folder, unencrypted. A mount point in `/Volumes` is removed together with the mount, so mounting without a custom mount point avoids this.
- **A tree walk can miss entries without an error when several run at once.** When several processes walk the same tree at the same time, macOS now and then ends one listing early. In 9 of 1,068 walks of six parallel `find`s on a vault, one `find` missed the last five entries of a folder and exited with status 0. FSKit never asks the volume for the missing entries (reported to Apple as FB25518911). It was not seen with one walk at a time.
- **A tree walk that removes entries can stop halfway in a very large folder.** Cryptomator keeps the names of listed folders in memory, within a sixteenth of the memory its Java runtime may use per volume. A folder with more names is read again whenever a listing returns to it after another folder. When its names changed meanwhile, the listing fails, and `find` and `cp -R` leave out the rest of that folder without an error. On a vault, `bfs -delete` left such a folder half removed, while `rm -rf` and `/usr/bin/find -delete` removed it. A folder of 200,000 names of 26 characters still fits when the runtime may use 512 MiB.

## Edge cases

Through macFUSE, the same vault behaves otherwise in each of these:

- Finder's Trash creates `.Trashes` in the vault's root. Through macFUSE, Finder deleted the file at once instead.
- The name `.fseventsd` in the root is reserved, so macOS keeps no history of file system events for the volume. Live events arrive as usual. An entry of that name already in the vault cannot be reached.
- A folder that holds a hidden folder, as named below, cannot be removed: `rmdir` fails with "Directory not empty". macFUSE removes such a folder together with its hidden entries.
- A symbolic link stores its target in composed Unicode form.
- A symbolic link whose target is longer than 1023 bytes cannot be read or followed: `readlink` and `cat` fail with "File name too long". A vault can hold one. Through macFUSE, `readlink` returns the target cut to 1023 bytes, and following the link fails as well.
- `touch -h` on a symbolic link reports success and changes nothing.
- An extended attribute or resource fork from 256 KiB up to at least 1 MiB is refused with "File too large". `cp` copies the data and exits with status 1, while Finder copies such a file without complaint. Through macFUSE, every extended attribute is refused.
- `rm` of a name that another process renames at the same moment can report success although nothing is removed.
- Replacing a folder of the vault with a file or a symbolic link from outside, while it is mounted, is not supported. A folder that another process replaced with a file or a symbolic link still showed with a wrong type 5 s later, and could not be read. Through macFUSE, the file or the link showed at once.
- A rename that replaces an existing entry is atomic only when a file replaces a file. With a folder or a symbolic link on either side, the target is removed first and is gone if the move then fails. Through macFUSE, the target is gone also when a file replaces a file.
- A time or permission change on a removed file that is still open is ignored.
- A request that changes several attributes at once, as `setattrlist` does, succeeds when the vault refuses one of them after another was applied. The refused attribute and those after it stay unchanged, and only Cryptomator's log reports it. Through macFUSE, such a request fails with "Input/output error", although what was applied stays.
- A file that was opened for writing only and then loses its owner-write permission cannot be read until it is closed: reading what macOS has not cached fails with "Permission denied".
- When Cryptomator quits unexpectedly, every access to the volume fails with "Input/output error", and only a forced unmount removes it: `umount -f`, or `diskutil unmount force` for a volume in `/Volumes`. Through macFUSE, accesses fail with "Device not configured", and a plain `umount` removes the mount.
- A volume in `/Volumes` is unmounted through Cryptomator or `diskutil unmount`. `umount` answers "Operation not permitted", where macFUSE unmounts.
- A volume in `/Volumes` gets a mount point named after it in ASCII: `Tresor Müller` is mounted at `/Volumes/Tresor Muller`. A character without an ASCII form, and `/`, becomes `_`. Finder shows the name unchanged. macFUSE keeps the name.

The same vault shows these through macFUSE as well:

- AppleDouble files (`._<name>`) and `.DS_Store` are hidden. Creating such a name fails with "Operation not permitted", where macFUSE answers "No such file or directory".
- Hard links cannot be created: `ln` fails with "Operation not supported", where macFUSE answers "Function not implemented".
- macOS follows a symbolic link itself, so an absolute target leads into the Mac's own file system, not into the vault.
- A symbolic link stores its target without a trailing slash and without doubled slashes.
- No symbolic link with a target of 1024 bytes or more can be created: macOS refuses it with "File name too long".
- `chmod -h` on a symbolic link reports success and changes nothing.
- The volume is case-sensitive.
- A modification or access time cannot be set on an entry whose owner may not read it: `touch` fails with "Permission denied", where macFUSE answers "Input/output error".
- A time later than 11 April 2262, 23:47:16 UTC, is set to that time.

## Plain directories

An app can also mount a plain directory. There, the above applies except where it names a vault, and beyond it:

- Creating an entry, or looking one up by name for the first time, takes longer the more entries its directory holds. With 5,000 files in one directory, creating them takes 14 s and `ls -l` 9 s, against 8 s and 2 s on a vault.
- While an app holds a file that is changed in place outside, what it has not read yet comes from the new version, so it can see parts of both.
- What an app writes to a file is lost when the file or its folder is renamed, moved or removed outside while the app holds it. Its `fsync` or `close` fails with "No such file or directory". When macOS wrote the data out by itself before, the error can come from a later `write` instead, or from no call at all, and the `close` succeeds. Until the app closes the file, an `fsync` of any other file on the volume fails with "No such file or directory" as well, although that file's data is stored.
- The directory must not hold two names that differ only in Unicode normalization.
- On a case-insensitive disk, a name that differs from an existing one only in case is reported as absent and cannot be created.
- A FIFO or a socket is shown as a regular file. Opening the socket fails with "Input/output error". Opening the FIFO waits until a process opens it for writing in the mounted directory itself, not through the volume. Removing the FIFO, or renaming a folder above it, waits for that writer as well. The rest of the volume stays usable meanwhile.
- A symbolic link whose target is not valid UTF-8 is shown with the invalid bytes replaced by `�`, so it leads elsewhere or nowhere.
