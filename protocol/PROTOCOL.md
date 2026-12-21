# Bridge Protocol

The FSKit extension (client) forwards file system operations to the JVM that called `mount()` (server) over a loopback TCP connection. This document is the normative description of protocol version **1**. Both codecs (`org.cryptomator.frontend.fskit.protocol` and `fskit/Sources/FSKitBridge`) implement it and are tested against the examples in `vectors/`.

## Primitives

All integers are big-endian. `u8`, `u16`, `u32`, `u64` are unsigned, `i32` and `i64` are signed (two's complement).

| Type | Encoding |
| --- | --- |
| `string` | `u16` byte length, then that many bytes of UTF-8 |
| `bool` | `u8`, 0 or 1 |
| `timestamp` | `i64` seconds since the epoch, `u32` nanoseconds |
| `type` | `u8`: 1 file, 2 directory, 3 symlink |
| `modes` | `u8` bit set: 1 read, 2 write |

## Frame

```
u32 length          number of bytes that follow
u8  kind            0 request, 1 response
u16 opcode
u64 requestId
u32 controlLength
    control         controlLength bytes
    payload         all remaining bytes of the frame
```

Limits: the control section is at most 64 KiB (65,536 bytes), the payload at most 1 MiB (1,048,576 bytes). A receiver validates `length` and `controlLength` before allocating. It closes the connection on a violation, on an unknown `kind` or `opcode`, and on a control section that is too short for its message or has bytes left over.

## Exchange

- The client may send a request without waiting for the responses to earlier ones. The server runs the requests it has received concurrently and answers each once, in any order.
- Request ids are unique within a connection and increase in the order the requests reach the connection. The server echoes `opcode` and `requestId`, and the client matches a response to its request by `requestId`.
- Requests that are outstanding at the same time are not ordered among themselves: each takes effect as if at one moment between its sending and its response. A client that needs one request to see the effect of another waits for that one's response before it sends the next.
- The server closes the connection on a frame that is not a request. The client closes it on a response whose `requestId` names no request in flight, or whose `kind` or `opcode` does not match that request.
- The first request on a connection must be `HELLO`. The server accepts exactly one connection that completes it.
- A `CHANGES` request may stay outstanding indefinitely. Every other request is answered once the server has carried it out.

A response's control section starts with `i32 status`:

| Status | Meaning |
| --- | --- |
| 0 | success; the fields listed for the response follow |
| > 0 | failure; a macOS `errno` value. No further fields follow. |
| -1 | invalid directory cookie. No further fields follow. |

Only requests to `WRITE` and responses to `READ` have a payload.

## Items

Items are addressed by `u64 nodeId`. 2 is the root directory and 1 its parent, matching FSKit's `FSItem.Identifier.rootDirectory` and `.parentOfRoot`. 3 and 4 are the directory `.fseventsd` and the file `no_log` in it, which the notes on the messages describe. The server assigns every other id from 64 upwards and never reuses one within a connection.

An `attributes` record:

```
type      type
u16       mode          permission bits
u64       size
u64       nodeId
u64       parentId
timestamp modified
timestamp accessed
timestamp created
u64       generation
```

`generation` orders the records of one item. The server draws it from one counter per connection, in one step with reading the attributes it stamps. Every request that changes an item's attributes reads them again once the change has completed. So of two records of an item, the one with the higher generation describes the later state. The server reads an item's record in the responses to `CREATE`, `OPEN`, `READ`, `GETATTR`, `READLINK`, `SETATTR`, `WRITE`, `RENAME`, `REMOVE` and `SYMLINK`, and in `CHANGES`, under the same exclusion as the requests that change the item. For a directory, that exclusion also covers every `CREATE`, `SYMLINK`, `REMOVE` and `RENAME` that names it as a parent. Such a record therefore shows every change with a lower generation completely and none with a higher one. A `LOOKUP` or `READDIR` response reads it without that exclusion and may show a change in progress. A record the server never changes, as those of `.fseventsd` and `no_log`, carries 0.

A `freeSpace` record:

```
u64       usableBytes   the space available in the backing store, read after the operation and any flush it caused. All ones (2^64 - 1) means unknown.
u64       generation
```

`generation` is drawn from the same counter, immediately before the usable space is read. A sample therefore reflects every change completed before its generation was drawn. So of two samples, the one with the higher generation is not older, even if it was read first. A sample whose usable space is unknown may carry 0.

## Messages

| Opcode | Name | Request control | Response control after `status` |
| --- | --- | --- | --- |
| 1 | `HELLO` | `u32 magic`, `u16 protocolVersion`, `token` (32 bytes) | |
| 2 | `STATFS` | | `u64 totalBytes`, `freeSpace` |
| 3 | `LOOKUP` | `u64 parentId`, `string name` | `attributes`, `string name` |
| 4 | `FORGET` | `u64 nodeId`, `u64 lookups` | `freeSpace` |
| 5 | `GETATTR` | `u64 nodeId` | `attributes` |
| 6 | `SETATTR` | `u64 nodeId`, `u8 valid`, `u64 size`, `u16 mode`, `timestamp accessed`, `timestamp modified` | `u8 applied`, `attributes`, `freeSpace` |
| 7 | `READDIR` | `u64 nodeId`, `u64 cookie`, `u64 verifier`, `bool wantAttributes` | `u64 verifier`, `bool more`, `u16 count`, `count` entries |
| 8 | `CREATE` | `u64 parentId`, `string name`, `type type`, `u16 mode` | `attributes`, `string name`, `attributes directoryAttributesBefore`, `attributes directoryAttributes`, `freeSpace` |
| 9 | `REMOVE` | `u64 nodeId`, `u64 parentId`, `string name` | `attributes`, `attributes directoryAttributesBefore`, `attributes directoryAttributes`, `freeSpace` |
| 10 | `RENAME` | `u64 nodeId`, `u64 sourceParentId`, `string sourceName`, `u64 destinationParentId`, `string destinationName` | `string name`, `attributes`, `attributes sourceDirectoryAttributesBefore`, `attributes sourceDirectoryAttributes`, `attributes destinationDirectoryAttributesBefore`, `attributes destinationDirectoryAttributes`, `bool replaced`, `attributes replacedAttributes` if `replaced`, `freeSpace` |
| 11 | `OPEN` | `u64 nodeId`, `modes modes` | `attributes` |
| 12 | `CLOSE` | `u64 nodeId`, `modes keptModes` | `freeSpace` |
| 13 | `READ` | `u64 nodeId`, `u64 offset`, `u32 length` | `attributes`; payload: the bytes read |
| 14 | `WRITE` | `u64 nodeId`, `u64 offset`; payload: the bytes to write | `u32 written`, `attributes`, `freeSpace` |
| 15 | `SYNC` | | `freeSpace` |
| 16 | `READLINK` | `u64 nodeId` | `attributes`, `string target` |
| 17 | `SYMLINK` | `u64 parentId`, `string name`, `string target` | `attributes`, `string name`, `attributes directoryAttributesBefore`, `attributes directoryAttributes`, `freeSpace` |
| 18 | `CHANGES` | | `u16 count`, `count` `attributes` |

Notes:

- `HELLO`: `magic` is `0x46534B4E` (`FSKN`). The server compares `magic` and `protocolVersion` first and answers a mismatch with `EPROTONOSUPPORT` (43) without interpreting the rest. A `HELLO` that cannot be decoded is answered the same way. The version must match exactly. A wrong token is answered with `EACCES` (13). After a non-zero status the server closes the connection.
- `FORGET`: `lookups` is the number of successful `LOOKUP`, `CREATE` and `SYMLINK` responses for the node that the client received and forgets with this request. The server counts the successful responses it sends for each node and forgets the node once every one of them has been forgotten. A lookup that overlaps the `FORGET` of its node therefore leaves the node known.
- `LOOKUP`, `CREATE`, `RENAME` and `SYMLINK` responses carry the item's name as the backing file system stores it, which may differ from the requested name in Unicode normalization.
- `SETATTR`: `valid` and `applied` are bit sets: 1 size, 2 mode, 4 accessed, 8 modified. Fields whose bit is not set in `valid` are ignored. A size or time the server cannot represent is answered with `EINVAL` (22), and nothing is applied. So is a time whose nanoseconds amount to a second or more. `applied` is the subset of `valid` that the server applied. An attribute that does not apply to the item is left out, as is a `mode` where the backing file system has no POSIX permissions, and a `size` the file already has. Such a size leaves the file and its modification time as they are. The server applies the size first. It applies the times before a `mode` that lacks the owner's read permission, and after any other `mode`. When the backing file system refuses an attribute after another has been applied, the response still has status 0, and `applied` leaves out the refused attribute and any not attempted yet. A refusal before any attribute has been applied is answered with its status.
- `CREATE` accepts the types file and directory. The server applies `mode` as given. If the backing file system refuses that once the item exists, the response still has status 0. A created file is open for reading and writing from then on, as after an `OPEN` with both modes, so that whoever creates it can write to it whatever its mode.
- `REMOVE` and `RENAME` name the item twice: by `nodeId`, and by its parent and its name in that parent. If the item no longer has that parent and that name, compared in Unicode normalization form C, the request is answered with `ENOENT` (2) and nothing changes: another rename moved the item meanwhile.
- `REMOVE` and `RENAME`: the `attributes` of an item that is removed or replaced are the ones read just before the change. `replaced` is set when the rename replaced an item the client was given a node id for.
- `CREATE`, `SYMLINK`, `REMOVE` and `RENAME` carry the record of each directory they change twice: read just before the change (`…Before`) and after it. Both are read under the exclusion the generation note describes, so the record from before shows a change made outside the volume just ahead of the request, which the record after it would hide. A rename within one directory carries the same record from before for both. A record from before that cannot be read fails the request, and nothing changes.
- `RENAME`: a rename that replaces nothing, or replaces a file with a file, is done in one step. Where the backing file system cannot do that, as across its file stores, the reply is `EXDEV` (18) and nothing has changed. A rename that replaces a directory or a symbolic link, or moves either onto an existing item, removes the target first. A directory cannot be renamed into itself or below itself (`EINVAL`, 22).
- `OPEN` replies with the item's attributes read after the open, which tell whether the item changed since the client last saw it. The items `.fseventsd` and `no_log` reply with their fixed records.
- `OPEN` of a directory or a symbolic link succeeds without opening anything. A `READ` or `WRITE` of a symbolic link is answered with `ENOTSUP` (45).
- `OPEN`, `READ` and `WRITE` of a file other than `no_log` need a successful `LOOKUP`, `CREATE` or `SYMLINK` response for it that the client has not forgotten yet. For a file known only from a listing they are answered with `ESTALE` (70), since the server drops the node of such a file whenever it needs the room for listings.
- An `OPEN`, `READ` or `WRITE` that needs more modes than the file's channel has, and a `SETATTR` of the size while the file has no channel with write mode, open the file again by its path. If the server finds that the path no longer names the file the channel was opened on, as after a sync tool replaced it through a rename, it answers `ESTALE` (70) and keeps the channel.
- While a file has a channel, the server keeps the file's size, modification time and key, which tells the file from one put in its place, as they were when the channel was opened, or after the server's own last `WRITE` or `SETATTR` of the size or modification time. A `WRITE`, and a `SETATTR` of a file's size or modification time, that finds them changed is answered with `ESTALE` (70), and nothing is applied. Something outside the volume changed the file, and what the client writes may be pages of the old version, which would go over the new one. Modification times less than a microsecond apart count as the same, since iCloud Drive moves a file's time by up to about 120 ns when it downloads the file again.
- A `WRITE`, and a `SETATTR` of the size or modification time, of a file whose attributes cannot be read fails with the read's status, and nothing is applied. When the file's path no longer resolves, as after its directory was renamed outside the volume, that status is `ENOENT` (2), since the file may have been changed at its new path. If the attributes cannot be read after the server's own change, or after a `READ` that opened the channel, the server keeps none. The next `OPEN`, `READ`, `WRITE` or `SETATTR` that reads them keeps them as it finds them.
- Before a `SYNC`, a reopen or a `CLOSE` saves what a channel with write mode holds, the server compares them as well. A file found changed loses writes, and a `SYNC` or `CLOSE` saves it all the same. A `SYNC` or a reopen does not save a file whose attributes cannot be read, and the request fails with the read's status. A `SYNC` still forces the other channels. A `CLOSE` saves such a file all the same, and the file loses writes.
- A file loses writes when a channel with write mode fails to close, which may lose what was written through it, when a `WRITE` or `SETATTR` is answered with `ESTALE` (70) because the file changed, and when a `SYNC`, a reopen or a `CLOSE` finds it changed, or a `CLOSE` cannot read it, as above. The client may send those writes again. So from then on, every `WRITE`, every `SETATTR` of the size or modification time, and every reopen by path that includes write mode is answered with `ESTALE` (70), since the file may have changed meanwhile. This lasts until the server forgets the node (see `FORGET`), or until a `CREATE` or `SYMLINK` gives the node a new entry at its path.
- `CLOSE`: `keptModes` are the modes that stay open. With none kept, the server closes the item's channel. If that close fails, the server answers with the failure's status, such as `EIO` (5). Otherwise, for a file that lost writes, it answers `ESTALE` (70), also when no channel was left: a failed close of the previous channel during a reopen answers that `OPEN`, `READ` or `WRITE` with the failure, which does not make the client drop the item.
- A client drops an item whose `CLOSE` fails, and one for which the server answers a `GETATTR`, `SETATTR`, `OPEN`, `READ`, `WRITE` or `READLINK` of it with `ESTALE` (70) or `ENOENT` (2), so that the next access looks its name up again. Once the server has forgotten the node, that lookup gets a new one, which can be opened for writing again.
- `READ`: `length` is at most the payload limit. Fewer bytes than requested mean the end of the file.
- `READ` and `WRITE` larger than the payload limit are split by the client into several requests.
- `SYNC` forces every open channel but one with write mode whose file it cannot read (see above). It waits for the close of a channel that is being closed, and does not force that one. Only `WRITE`, `SETATTR` and `CREATE` leave data in a channel for it to force. A `SYNC` covers those of them whose responses the client had received before it sent the `SYNC`, and not one that is outstanding at the same time. So a client may answer a sync itself while none of them is outstanding and each was followed by a successful `SYNC` sent after its response arrived.
- `READLINK` replies with the target of a symbolic link as the backing file system returns it. An item that is no symbolic link is answered with `EINVAL` (22). A target of more than 1023 bytes, the longest macOS passes on, is answered with `ENAMETOOLONG` (63).
- `SYMLINK`: the server stores `target` in the form a path of the backing file system gives it, which may drop a trailing slash or change the Unicode normalization. It neither resolves the target nor checks that it exists, and it applies no mode. An existing `name` is answered with `EEXIST` (17). A target that takes more than 1023 bytes in that form is answered with `ENAMETOOLONG` (63).
- `CHANGES` asks for the attributes of the items that may have changed outside the volume, which the server learns from a source of its own, such as file system events of the backing store. The server answers it once it has sampled any, with at most as many records as fit into one control section. While more are left to report, it answers the next `CHANGES` at once. A server without such a source answers `ENOTSUP` (45). A request still outstanding when the session ends gets no response, as any other request in flight. The client keeps at most one `CHANGES` outstanding.
- `CHANGES` reports the root and every item that the client holds through a `LOOKUP`, `CREATE` or `SYMLINK` response. The server reports every item it sampled, whether it changed or not: which one changed is for the client to decide, against what it was given before. A client should treat modification times less than a microsecond apart as the same, as the server does for a file with a channel.
- The root directory holds a directory `.fseventsd` (id 3) with an empty file `no_log` (id 4) in it, which keeps macOS from storing a log of file system events on the volume. The server stores neither, leaves the directory out of the root's listing, and passes no request on to an entry of that name in the backing file system. A `CREATE` or `SYMLINK` of `.fseventsd` in the root is answered with `EEXIST` (17). A request that would change either item, create an item in the directory, open one for writing, or move an item onto or into the directory is answered with `EPERM` (1). The directory's listing never changes and always has the same verifier. Its cookies, and the answers to a request that continues it, follow the rules for a stored directory.
- The names `.DS_Store` and every name longer than `._` that starts with `._`, compared exactly, are hidden. A `LOOKUP` of such a name is answered with `ENOENT` (2) whatever the parent, so a client may answer it itself. Listings leave such names out. A `CREATE` or `SYMLINK` of such a name, and a `RENAME` onto one, is answered with `EPERM` (1).
- A directory whose entries are all hidden, and none of them a directory, counts as empty: a `REMOVE` of it, or a `RENAME` of a directory onto it, deletes those entries first. Such a request for a directory that holds anything else, or a hidden directory, is answered with `ENOTEMPTY` (66), and the server deletes nothing. A backing file system whose own `rmdir` deletes `._` files may have deleted them all the same, as macOS does on its own disks for a directory that holds nothing but `._` names.
- On a backing file system that ignores case, a name that differs only in case from the stored name of an entry, where the server can read that stored name, does not name the entry. Below a directory the server may search but not list, neither does a name that reaches an entry whose stored name the server cannot tell. The notes on `.fseventsd` and on hidden names take precedence. A `LOOKUP` of such a name is answered with `ENOENT` (2). A `CREATE` of a file under it is answered with `EPERM` (1), since a client may react to `EEXIST` (17) after such a lookup by looking the name up and creating it again, without end. A `CREATE` of a directory under it, a `SYMLINK` of it and a `RENAME` of another item onto it are answered with `EEXIST` (17).

### Directory listings

A `READDIR` entry:

```
string name
type   type
u64    nodeId
u64    nextCookie
bool   hasAttributes
       attributes      if hasAttributes
```

- A listing is the names a directory held when it was listed. Entries 0 and 1 of every listing are `.` and `..`. The other names follow, sorted by their UTF-16 code units. The root directory's `..` carries the root's own id. With `wantAttributes` set, the server skips those two.
- A listing's verifier is a fingerprint of its names: listings of the same names have the same verifier, and listings of other names have another. A verifier is never 0.
- A cookie names the position of an entry in a listing and is opaque to the client. The rules below refer to its two halves, whose layout is the server's own. The upper 32 bits hold the listing's tag, 31 bits of its verifier that are never 0. The lower 32 bits hold the entry's index. So every cookie is positive.
- Cookie 0 lists the directory, whatever verifier was sent. Any other cookie continues the listing of that directory that the request names:
  - If the verifier of the request has the cookie's tag, the verifier names the listing.
  - If the verifier is 0 or has another tag, the cookie's tag names the listing. macOS now and then continues a listing without its verifier.
- The server keeps a listing while it has room for it. An entry created since the directory was listed is missing from its listing.
- A page reads each entry's type and attributes when it is built, and leaves out an entry that is gone.
- To continue a listing it no longer keeps, the server lists the directory again. If the names give a verifier the request names, the listing continues with the same cookies. If they give another, the directory has changed, and the request is answered with `EIO` (5).
- A request whose cookie's tag names the listing is also answered with `EIO` when several listings the server keeps of that directory have that tag.
- The server finds the listing before it looks at the cookie's index, so a request whose listing it cannot find is answered with `EIO` whatever the index. A cookie whose upper 32 bits are 0 carries no tag and names no listing.
- An index equal to the listing's length is the normal end: the response has status 0, no entries and `more` unset.
- A larger index yields status -1.
- A page holds no more entries than fit into the control limit, and may hold fewer. `more` tells whether entries follow the last one of the page. A response without entries has `more` unset.

## Manifest

The server writes a manifest file named `manifest` into the directory the volume is mounted from, which the client receives as its resource. The client reads it to find the server.

```
u16    protocolVersion
u16    port              loopback TCP port
       token             32 bytes
string volumeName
```

## Example messages

Each file in `vectors/` holds one example: its decoded field values, a line `hex:`, and the encoded bytes in hexadecimal (whitespace is insignificant). Lines starting with `#` are comments.

- `frame.txt` is a frame with opaque `control` and `payload`.
- `manifest.txt` is a manifest.
- Every other file is a frame followed by the fields of the message it carries, in wire order: `kind`, `opcode`, `requestId`, then `status` for a response, then the message's fields. Fields that only announce what follows (`count`, `hasAttributes`, `replaced`) have no line of their own: the list elements or the optional record they announce do.

Values are written as follows: integers in decimal, strings as raw text, byte strings and payloads in lowercase hexadecimal, booleans as `true` or `false`, enumerations in lowercase. Fields of a nested record are prefixed with the record's name and a dot, list elements with the list's name and an index in brackets. An absent optional record has no lines. No example uses an integer of 2^63 or more.

Until version 1.0.0, an example changes together with this document and both codecs. From then on, one changes only together with a bump of `protocolVersion`.
