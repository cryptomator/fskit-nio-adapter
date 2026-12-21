package org.cryptomator.frontend.fskit.fs;

import org.cryptomator.frontend.fskit.protocol.FrameCodec;
import org.cryptomator.frontend.fskit.protocol.Messages;
import org.cryptomator.frontend.fskit.protocol.Messages.Attributes;
import org.cryptomator.frontend.fskit.protocol.Messages.ChangesRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.ChangesResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.CloseRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.CloseResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.CreateRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.CreateResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.DirectoryEntry;
import org.cryptomator.frontend.fskit.protocol.Messages.Failure;
import org.cryptomator.frontend.fskit.protocol.Messages.ForgetRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.ForgetResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.FreeSpace;
import org.cryptomator.frontend.fskit.protocol.Messages.GetattrRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.GetattrResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.HelloRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.LookupRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.LookupResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.NodeType;
import org.cryptomator.frontend.fskit.protocol.Messages.OpenRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.OpenResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.ReadRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.ReadResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.ReaddirRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.ReaddirResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.ReadlinkRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.ReadlinkResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.RemoveRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.RemoveResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.RenameRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.RenameResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.Request;
import org.cryptomator.frontend.fskit.protocol.Messages.Response;
import org.cryptomator.frontend.fskit.protocol.Messages.SetattrRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.SetattrResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.StatfsRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.StatfsResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.SymlinkRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.SymlinkResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.SyncRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.SyncResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.Timestamp;
import org.cryptomator.frontend.fskit.protocol.Messages.WriteRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.WriteResponse;
import org.jetbrains.annotations.Nullable;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.io.Closeable;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.AccessDeniedException;
import java.nio.file.CopyOption;
import java.nio.file.DirectoryIteratorException;
import java.nio.file.DirectoryNotEmptyException;
import java.nio.file.DirectoryStream;
import java.nio.file.FileAlreadyExistsException;
import java.nio.file.FileStore;
import java.nio.file.FileSystems;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.NoSuchFileException;
import java.nio.file.OpenOption;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.nio.file.attribute.BasicFileAttributeView;
import java.nio.file.attribute.BasicFileAttributes;
import java.nio.file.attribute.FileAttribute;
import java.nio.file.attribute.FileTime;
import java.nio.file.attribute.PosixFileAttributeView;
import java.nio.file.attribute.PosixFileAttributes;
import java.nio.file.attribute.PosixFilePermission;
import java.nio.file.attribute.PosixFilePermissions;
import java.text.Normalizer;
import java.time.DateTimeException;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Objects;
import java.util.Set;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.locks.Lock;
import java.util.function.Consumer;
import java.util.function.UnaryOperator;
import java.util.stream.Stream;

import static org.cryptomator.frontend.fskit.fs.PathLocks.Requirement.readEntries;
import static org.cryptomator.frontend.fskit.fs.PathLocks.Requirement.readPath;
import static org.cryptomator.frontend.fskit.fs.PathLocks.Requirement.writeEntries;
import static org.cryptomator.frontend.fskit.fs.PathLocks.Requirement.writePath;

/**
 * Serves the operations of one mounted volume against a root {@link Path}.
 * <p>
 * Requests run concurrently. Each operation takes the lock set of {@link PathLocks} that its entries need, then the data locks of its nodes, in ascending node id where it needs several. An operation reads its nodes' paths before it takes the set. Once it holds the set, it checks that they are unchanged, and otherwise starts again. A {@code SYNC} reads the attributes of a file it saves without the set first, and takes the set only when the file's path did not resolve or a rename moved the file meanwhile (see {@link #forceWithoutPathLocks}). An entry's attributes are read, stamped with a generation and published under its sampling lock, and every operation that changes them samples them again afterwards, so that a higher generation always means a later state. Which responses also read them under the node's data lock, and for a directory under the read lock of its entries, is part of the protocol (see its generation note).
 * <p>
 * Lock order, outermost first: the lock set, data locks, a sampling lock or the monitor of an unlinked node, the monitor of {@link DirectorySnapshots} or of {@link ChangeTracker}, the monitor of {@link NodeTable}.
 */
@SuppressWarnings("OctalInteger")
public class FileSystemOperations implements Closeable {

	private static final Logger LOG = LoggerFactory.getLogger(FileSystemOperations.class);
	private static final int DEFAULT_FILE_MODE = 0644;
	private static final int DEFAULT_DIRECTORY_MODE = 0755;
	private static final int FIRST_CHILD_INDEX = 2; // listings start with "." and ".."
	private static final int MAX_LINK_TARGET_BYTES = 1023; // macOS cuts a longer target off without an error

	private final boolean readOnly;
	private final FileStore fileStore;
	private final boolean posix;
	private final NodeTable nodes;
	private final DirectorySnapshots snapshots;
	private final PathLocks locks;
	private final EventLogOptOut eventLogOptOut;
	private final @Nullable OutsideChanges source;
	private final @Nullable ChangeTracker changes;
	// 0 is left to records that never change and to an unknown usable space
	private final AtomicLong generations = new AtomicLong();

	public FileSystemOperations(Path root, boolean readOnly) throws IOException {
		this(root, readOnly, null);
	}

	/**
	 * @param source Reports changes that something else makes to the backing store, which {@code CHANGES} requests then report. These operations close it.
	 */
	public FileSystemOperations(Path root, boolean readOnly, @Nullable OutsideChanges source) throws IOException {
		this.readOnly = readOnly;
		this.fileStore = Files.getFileStore(root);
		this.posix = fileStore.supportsFileAttributeView(PosixFileAttributeView.class);
		this.nodes = new NodeTable(root);
		this.snapshots = new DirectorySnapshots(nodes, listingBudget());
		this.locks = new PathLocks(root);
		this.eventLogOptOut = new EventLogOptOut(now());
		this.source = source;
		ChangeTracker tracker = new ChangeTracker(nodes);
		this.changes = source != null && source.start(tracker::signal) ? tracker : null;
	}

	public Response handle(Request request) {
		try {
			Response answer = eventLogOptOut.handle(request);
			if (answer != null) {
				return answer;
			}
			return switch (request) {
				case HelloRequest _ -> throw new StatusException(Errno.EINVAL);
				case StatfsRequest _ -> statfs();
				case LookupRequest r -> lookup(r);
				case ForgetRequest r -> forget(r);
				case GetattrRequest r -> getattr(r);
				case SetattrRequest r -> setattr(r);
				case ReaddirRequest r -> readdir(r);
				case CreateRequest r -> create(r);
				case RemoveRequest r -> remove(r);
				case RenameRequest r -> rename(r);
				case OpenRequest r -> open(r);
				case CloseRequest r -> close(r);
				case ReadRequest r -> read(r);
				case WriteRequest r -> write(r);
				case SyncRequest _ -> sync();
				case ReadlinkRequest r -> readlink(r);
				case SymlinkRequest r -> symlink(r);
				case ChangesRequest _ -> changes();
			};
		} catch (IOException | RuntimeException e) {
			int status = Errno.of(e);
			if (status == Errno.EIO && !(e instanceof StatusException)) {
				reportUnexpectedFailure(request, e);
			}
			return new Failure(status);
		}
	}

	/**
	 * Ends a {@code CHANGES} request that waits, and answers every later one at once. Called once no further request will arrive, so that the requests in flight can return.
	 */
	public void closeChanges() {
		if (changes != null) {
			changes.close();
		}
	}

	/**
	 * Stops the source of outside changes, closes every open channel and forgets every node. Called once no request is running anymore.
	 */
	@Override
	public void close() {
		if (source != null) {
			source.close();
		}
		nodes.clear();
	}

	/* operations */

	private StatfsResponse statfs() throws IOException {
		return new StatfsResponse(fileStore.getTotalSpace(), sampleFreeSpace());
	}

	private LookupResponse lookup(LookupRequest request) throws IOException {
		// ahead of every check of the parent, since the extension answers the same without asking
		if (HiddenNames.contains(request.name())) {
			throw new StatusException(Errno.ENOENT);
		}
		return readingDirectory(request.parentId(), directory -> {
			// resolved before the sampling lock, since it may list the whole directory
			Child child = findChild(directory, request.name());
			if (child == null || !child.sameName()) {
				throw new NoSuchFileException(request.name());
			}
			try (var _ = locks.sample(child.path())) {
				BasicFileAttributes attributes = readFileAttributes(child.path());
				// counts the lookup, which keeps a FORGET from removing the node before the reply. Nothing from here on can fail.
				Node node = hold(child.path(), typeOf(attributes), directory);
				return new LookupResponse(publish(node, attributes), name(node));
			}
		});
	}

	private ForgetResponse forget(ForgetRequest request) throws IOException {
		Node node = nodes.find(request.nodeId());
		if (node != null) {
			try (var _ = lockDataForWriting(node)) {
				nodes.forget(node, request.lookups());
			}
		}
		return new ForgetResponse(freeSpace());
	}

	private GetattrResponse getattr(GetattrRequest request) throws IOException {
		return new GetattrResponse(onNode(request.nodeId(), false, this::refresh));
	}

	private SetattrResponse setattr(SetattrRequest request) throws IOException {
		assertWritable();
		return onNode(request.nodeId(), true, node -> {
			if ((request.valid() & Messages.ATTRIBUTE_SIZE) != 0 && request.size() < 0) {
				throw new StatusException(Errno.EINVAL);
			}
			int times = request.valid() & (Messages.ATTRIBUTE_ACCESSED | Messages.ATTRIBUTE_MODIFIED);
			// converted before anything is applied, so that a time the conversion rejects fails the request with nothing changed
			FileTime modified = (times & Messages.ATTRIBUTE_MODIFIED) != 0 ? fileTime(request.modified()) : null;
			FileTime accessed = (times & Messages.ATTRIBUTE_ACCESSED) != 0 ? fileTime(request.accessed()) : null;
			boolean modeRequested = (request.valid() & Messages.ATTRIBUTE_MODE) != 0 && posix;
			if (modeRequested) {
				// setting permissions follows a link, and the entry may have become one since its type was last read
				refresh(node);
			}
			// permissions and times are set by path, which a removed item no longer has: a file created under its old name since must stay untouched
			boolean settableByPath = !node.unlinked && node.type != NodeType.SYMLINK;
			boolean setsMode = modeRequested && settableByPath;
			boolean setsTimes = times != 0 && settableByPath;
			// the backing file system may need the owner's read permission to set times, so they go ahead of a mode without it and after a mode with it
			boolean timesFirst = setsMode && (request.mode() & 0400) == 0;
			boolean setsSize = (request.valid() & Messages.ATTRIBUTE_SIZE) != 0 && node.type == NodeType.FILE;
			// a change of the size or the modification time would carry the version past a change made outside. Checked whatever the type last read, which a replacement outside may have changed.
			boolean changesVersion = (request.valid() & Messages.ATTRIBUTE_SIZE) != 0 || setsTimes && (times & Messages.ATTRIBUTE_MODIFIED) != 0;
			Node.Version start = changesVersion ? beginChange(node) : null;
			int applied = 0;
			boolean sizeEstablished = false;
			try {
				if (setsSize) {
					// a size the file already has changes neither it nor its time, which a client that compares the reply relies on
					if (truncateOrExpand(node, request.size())) {
						applied |= Messages.ATTRIBUTE_SIZE;
					}
					sizeEstablished = true;
				}
				if (setsTimes && timesFirst) {
					setTimes(node.path, modified, accessed);
					applied |= times;
				}
				if (setsMode) {
					setPermissions(node.path, FileAttributesUtil.octalModeToPosixPermissions(request.mode()));
					applied |= Messages.ATTRIBUTE_MODE;
				}
				if (setsTimes && !timesFirst) {
					setTimes(node.path, modified, accessed);
					applied |= times;
				}
			} catch (IOException | RuntimeException e) {
				if (applied == 0) {
					if (setsSize) {
						// a size change may have written part of what it was asked for
						recover(node, start, e);
					} else if (start != null) {
						// nothing was applied, so the file is still the version the change started from
						node.version = start;
					}
					throw e;
				}
				FailureLog.warn(LOG, "Unable to apply every attribute requested for node " + node.id + ". Replying with the ones that took effect.", e);
			}
			int established = sizeEstablished ? applied | Messages.ATTRIBUTE_SIZE : applied;
			Attributes attributes = refreshAfterChange(node, last -> new Attributes(last.type(), //
					(established & Messages.ATTRIBUTE_MODE) != 0 ? request.mode() : last.mode(), //
					(established & Messages.ATTRIBUTE_SIZE) != 0 ? request.size() : last.size(), //
					last.nodeId(), last.parentId(), //
					(established & Messages.ATTRIBUTE_MODIFIED) != 0 ? request.modified() : last.modified(), //
					(established & Messages.ATTRIBUTE_ACCESSED) != 0 ? request.accessed() : last.accessed(), //
					last.created(), last.generation()), read -> {
				if (start != null) {
					node.version = start.after(read, (established & Messages.ATTRIBUTE_SIZE) != 0);
				} else {
					seedVersion(node, read);
				}
			});
			return new SetattrResponse(applied, attributes, freeSpace());
		});
	}

	private ReaddirResponse readdir(ReaddirRequest request) throws IOException {
		return readingDirectory(request.nodeId(), directory -> {
			DirectorySnapshots.Snapshot snapshot;
			if (request.cookie() == 0) {
				List<String> names = list(directory);
				snapshot = snapshots.add(directory.id, DirectorySnapshots.verifierOf(names), names);
			} else {
				snapshot = continued(directory, request);
			}
			try {
				return page(directory, snapshot, request);
			} finally {
				snapshots.unpin(snapshot);
			}
		});
	}

	/**
	 * @return The listing a request with a cookie other than 0 continues, pinned
	 */
	private DirectorySnapshots.Snapshot continued(Node directory, ReaddirRequest request) throws IOException {
		boolean byVerifier = DirectorySnapshots.namesListingByVerifier(request);
		DirectorySnapshots.Snapshot snapshot = byVerifier ? snapshots.get(directory.id, request.verifier()) : snapshots.getByTag(directory.id, DirectorySnapshots.tagIn(request.cookie()));
		if (snapshot == null) {
			// the cache does not hold the listing this request continues. Its cookies mean the same only if the directory still holds the same names. Where the cookie's tag names the listing, only those 31 bits of the verifier are compared.
			List<String> names = list(directory);
			long verifier = DirectorySnapshots.verifierOf(names);
			if (!DirectorySnapshots.continues(request, verifier)) {
				LOG.warn("Unable to continue a listing of node {}: it is not cached, and the names the directory holds now give another verifier.", directory.id);
				throw new StatusException(Errno.EIO);
			}
			LOG.debug("Restored a listing of node {}.", directory.id);
			snapshot = snapshots.add(directory.id, verifier, names);
		}
		if (!byVerifier && request.verifier() != 0) {
			LOG.warn("Continued a listing of node {} by the tag of its cookie, although the request carried the verifier of another listing.", directory.id);
		}
		return snapshot;
	}

	private ReaddirResponse page(Node directory, DirectorySnapshots.Snapshot snapshot, ReaddirRequest request) throws IOException {
		List<String> names = snapshot.names();
		int index = firstIndex(request, names.size());
		List<DirectoryEntry> page = new ArrayList<>();
		int capacity = ReaddirResponse.ENTRIES_CAPACITY;
		for (; index < names.size(); index++) {
			String name = names.get(index);
			int length = DirectoryEntry.maxEncodedLength(name);
			if (length > capacity) {
				break;
			}
			DirectoryEntry resolved = resolve(directory, name, index, DirectorySnapshots.cookieOf(snapshot.verifier(), index + 1), request.wantAttributes());
			// an entry that vanished takes no room, so a page is empty only at the end of the listing
			if (resolved != null) {
				page.add(resolved);
				capacity -= length;
			}
		}
		return new ReaddirResponse(snapshot.verifier(), index < names.size(), page);
	}

	private CreateResponse create(CreateRequest request) throws IOException {
		assertWritable();
		return addingEntry(request.parentId(), request.name(), (directory, target) -> create(request, directory, target));
	}

	private CreateResponse create(CreateRequest request, Node directory, Path target) throws IOException {
		Set<PosixFilePermission> permissions = FileAttributesUtil.octalModeToPosixPermissions(request.mode());
		FileAttribute<?>[] initialPermissions = posix ? new FileAttribute<?>[]{PosixFilePermissions.asFileAttribute(permissions)} : new FileAttribute<?>[0];
		Attributes directoryBefore = refresh(directory);
		FileChannel channel = null;
		switch (request.type()) {
			// whoever creates a file may write to it whatever its mode, which takes a channel opened while creating it.
			// NOFOLLOW_LINKS: cryptofs would otherwise create the target of a link that has the name, although the file has to be new
			case FILE -> {
				try {
					channel = openChannel(target, Set.of(StandardOpenOption.CREATE_NEW, StandardOpenOption.READ, StandardOpenOption.WRITE, LinkOption.NOFOLLOW_LINKS), initialPermissions);
				} catch (FileAlreadyExistsException e) {
					Child existing;
					try {
						existing = findChild(directory, request.name());
					} catch (IOException | RuntimeException suppressed) {
						e.addSuppressed(suppressed);
						throw e;
					}
					if (existing != null && !existing.sameName()) {
						// a case variant on a case-insensitive store, which a lookup reports as absent. On EEXIST the kernel would look the name up and create it again without end, since an open with O_CREAT but without O_EXCL retries.
						throw new StatusException(Errno.EPERM);
					}
					throw e;
				}
			}
			case DIRECTORY -> Files.createDirectory(target, initialPermissions);
			case SYMLINK -> throw new StatusException(Errno.ENOTSUP);
		}
		if (posix) {
			applyExactly(target, permissions);
		}
		return added(target, request.type(), request.mode(), 0, directory, directoryBefore, channel, CreateResponse::new);
	}

	@FunctionalInterface
	private interface AddedReply<R> {

		R of(Attributes attributes, String name, Attributes directoryAttributesBefore, Attributes directoryAttributes, FreeSpace freeSpace);
	}

	/**
	 * Gives an entry that was just created in a directory its node and builds the reply. The type, mode and size are what the entry was created with, which the reply reports if its attributes cannot be read.
	 *
	 * @param directoryBefore The directory's attributes, read under the write lock of its entries before the entry was created
	 * @param channel The channel the entry was created with, or {@code null}
	 */
	private <R> R added(Path entry, NodeType type, int mode, long size, Node directory, Attributes directoryBefore, @Nullable FileChannel channel, AddedReply<R> reply) {
		Node node = hold(storedPathOrElse(entry), type, directory);
		try (var _ = lockDataForWriting(node)) {
			closeLeftoverChannel(node);
			node.writeLost = false;
			if (channel != null) {
				nodes.setChannel(node, channel, Messages.MODE_READ | Messages.MODE_WRITE, null);
			}
			Timestamp now = now();
			Attributes attributes = refreshAfterChange(node, _ -> new Attributes(type, mode, size, node.id, node.parentId, now, now, now, 0), read -> seedVersion(node, read));
			return reply.of(attributes, name(node), directoryBefore, refreshAfterChange(directory, UnaryOperator.identity()), freeSpace());
		}
	}

	// the mode an entry is created with is cut down by this process's umask, although the kernel has applied the caller's already
	private void applyExactly(Path created, Set<PosixFilePermission> permissions) {
		try {
			setPermissions(created, permissions);
		} catch (IOException | RuntimeException e) {
			FailureLog.warn(LOG, "Unable to set the permissions of a created entry.", e);
		}
	}

	/**
	 * Closes the node's channel. Also when that close fails, a node sampled while the channel was open is sampled again.
	 */
	private void closeChannel(Node node) throws IOException {
		try {
			nodes.closeChannel(node);
		} finally {
			if (changes != null) {
				changes.channelClosed(node);
			}
		}
	}

	private void closeQuietly(Node node, Exception failure) {
		try {
			closeChannel(node);
		} catch (IOException | RuntimeException e) {
			failure.addSuppressed(e);
		}
	}

	// a node still mapped at the path of a new entry stands for one that was deleted outside the volume, and its channel would otherwise be dropped unclosed
	private void closeLeftoverChannel(Node node) {
		try {
			closeChannel(node);
		} catch (IOException | RuntimeException e) {
			FailureLog.warn(LOG, "Unable to close the channel of an entry that was deleted outside the volume.", e);
		}
	}

	private RemoveResponse remove(RemoveRequest request) throws IOException {
		assertWritable();
		while (true) {
			Node node = linked(request.nodeId());
			Node directory = linkedDirectory(request.parentId());
			Path path = node.path;
			Path directoryPath = directory.path;
			try (var _ = lock(readPath(directoryPath), writeEntries(directoryPath), writePath(path))) {
				if (!at(node, path) || !at(directory, directoryPath)) {
					continue;
				}
				if (!named(node, directory, request.name())) {
					throw new StatusException(Errno.ENOENT);
				}
				try (var _ = lockData(node, true)) {
					Attributes attributes = refresh(node);
					Attributes directoryBefore = refresh(directory);
					try {
						Files.delete(node.path);
					} catch (DirectoryNotEmptyException e) {
						deleteHiddenEntries(node.path);
						Files.delete(node.path);
					}
					nodes.unlink(node);
					return new RemoveResponse(attributes, directoryBefore, refreshAfterChange(directory, UnaryOperator.identity()), freeSpace());
				}
			}
		}
	}

	private RenameResponse rename(RenameRequest request) throws IOException {
		assertWritable();
		while (true) {
			Node node = linked(request.nodeId());
			Node sourceDirectory = linkedDirectory(request.sourceParentId());
			Node destinationDirectory = linkedDirectory(request.destinationParentId());
			checkNewName(request.destinationName());
			Path path = node.path;
			Path sourcePath = sourceDirectory.path;
			Path destinationPath = destinationDirectory.path;
			Path target = destinationPath.resolve(compose(request.destinationName()));
			try (var _ = lock(readPath(sourcePath), writeEntries(sourcePath), readPath(destinationPath), writeEntries(destinationPath), writePath(path), writePath(target))) {
				if (!at(node, path) || !at(sourceDirectory, sourcePath) || !at(destinationDirectory, destinationPath)) {
					continue;
				}
				if (!named(node, sourceDirectory, request.sourceName())) {
					throw new StatusException(Errno.ENOENT);
				}
				return rename(request, node, sourceDirectory, destinationDirectory);
			}
		}
	}

	private RenameResponse rename(RenameRequest request, Node node, Node sourceDirectory, Node destinationDirectory) throws IOException {
		if (node.type == NodeType.DIRECTORY && destinationDirectory.path.startsWith(node.path)) {
			// A directory cannot move into itself or below itself. The kernel forwards such a request, and cryptofs carries it out, which detaches the directory and everything in it.
			throw new StatusException(Errno.EINVAL);
		}
		Child existing = findChild(destinationDirectory, request.destinationName());
		// the entry this rename would replace. The renamed entry itself, found under another spelling, does not count.
		Child other = existing != null && !existing.path().equals(node.path) ? existing : null;
		if (other != null && !other.sameName()) {
			// a case variant on a case-insensitive store: this volume reports it as absent, so the move must not replace it
			throw new StatusException(Errno.EEXIST);
		}
		Node replaced = other != null ? nodes.find(other.path()) : null;
		try (var _ = lockDataForWriting(node, replaced)) {
			assertNotForgotten(node);
			// read just before the change, which decides how to move and is what the reply reports of the replaced item. A store whose real paths are not checked for existence, as cryptofs, may have named an entry that is not there.
			BasicFileAttributes otherAttributes = other != null ? sampleBeforeReplacing(other.path(), replaced) : null;
			if (otherAttributes == null) {
				replaced = null;
			}
			Path target = existing != null && existing.sameName() ? existing.path() : destinationDirectory.path.resolve(compose(request.destinationName()));
			Attributes sourceDirectoryBefore = refresh(sourceDirectory);
			Attributes destinationDirectoryBefore = destinationDirectory == sourceDirectory ? sourceDirectoryBefore : refresh(destinationDirectory);
			try {
				// A move that is not atomic may copy the source and delete it, which leaves an open channel on the deleted file.
				// It also deletes the target before anything has taken its place.
				// Where the atomic move of the first two cases is impossible, as across file stores below the root, the reply is EXDEV and the caller copies, as it does between volumes.
				if (otherAttributes == null) {
					move(node.path, target, StandardCopyOption.ATOMIC_MOVE);
				} else if (otherAttributes.isRegularFile() && node.type == NodeType.FILE) {
					move(node.path, target, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
				} else {
					// cryptofs cannot replace a directory or a link in one step
					try {
						move(node.path, target, StandardCopyOption.REPLACE_EXISTING);
					} catch (DirectoryNotEmptyException e) {
						if (node.type != NodeType.DIRECTORY) {
							throw e;
						}
						// a directory that holds only hidden files looks empty, and an empty one may be replaced
						deleteHiddenEntries(target);
						move(node.path, target, StandardCopyOption.REPLACE_EXISTING);
					}
				}
			} catch (FileAlreadyExistsException e) {
				// A vault keeps a target that appeared after the lookup, since the move may not replace it. cryptofs before 2.12.0 also refuses to replace an open file.
				throw new StatusException(Errno.EBUSY);
			}
			if (replaced != null) {
				nodes.unlink(replaced);
			}
			// the backing file system decides which spelling it stores, so the name has to be read back
			nodes.move(node, storedPathOrElse(target), destinationDirectory);
			// listings of the moved directory and below it hold names, which are resolved against the directory's path when they are served
			Attributes attributes = refreshAfterChange(node, last -> new Attributes(last.type(), last.mode(), last.size(), last.nodeId(), destinationDirectory.id, last.modified(), last.accessed(), last.created(), last.generation()));
			return new RenameResponse(name(node), attributes, sourceDirectoryBefore, refreshAfterChange(sourceDirectory, UnaryOperator.identity()), destinationDirectoryBefore, refreshAfterChange(destinationDirectory, UnaryOperator.identity()), replaced != null ? replaced.attributes : null, freeSpace());
		}
	}

	/**
	 * @return The attributes of the entry a rename is about to replace, or {@code null} if there is none
	 */
	private @Nullable BasicFileAttributes sampleBeforeReplacing(Path path, @Nullable Node replaced) throws IOException {
		try (var _ = locks.sample(path)) {
			BasicFileAttributes attributes = readFileAttributes(path);
			if (replaced != null) {
				publish(replaced, attributes);
			}
			return attributes;
		} catch (NoSuchFileException e) {
			return null;
		}
	}

	private OpenResponse open(OpenRequest request) throws IOException {
		return onNode(request.nodeId(), true, node -> {
			boolean opened = node.channel == null;
			// macOS opens a link itself to copy it. Like a directory, a link gets no channel, so nothing is followed.
			if (node.type == NodeType.FILE) {
				ensureOpen(node, request.modes() & (Messages.MODE_READ | Messages.MODE_WRITE));
			}
			try {
				return new OpenResponse(refresh(node, read -> seedVersion(node, read)));
			} catch (IOException | RuntimeException e) {
				// the client takes a failed open for none and never closes what it opened
				if (opened) {
					closeQuietly(node, e);
				}
				throw e;
			}
		});
	}

	private CloseResponse close(CloseRequest request) throws IOException {
		return onNode(request.nodeId(), true, node -> {
			if ((request.keptModes() & (Messages.MODE_READ | Messages.MODE_WRITE)) == 0) {
				try {
					checkBeforeSave(node);
				} catch (IOException e) {
					// the close saves all the same, and whether that went over a change made outside cannot be told afterwards
					node.writeLost = true;
				} catch (RuntimeException e) {
					FailureLog.warn(LOG, "Unable to read the attributes of node " + node.id + " before closing its channel.", e);
					node.writeLost = true;
				}
				closeChannel(node);
				if (node.writeLost) {
					// writes stay refused until FSKit forgets the item, which only a revoke brings about, so every close of a node that lost writes fails and the extension revokes the item
					throw new StatusException(Errno.ESTALE);
				}
			}
			return new CloseResponse(freeSpace());
		});
	}

	private ReadResponse read(ReadRequest request) throws IOException {
		return underPathLock(request.nodeId(), node -> {
			if (request.offset() < 0 || request.length() < 0 || request.length() > FrameCodec.MAX_PAYLOAD_LENGTH) {
				throw new StatusException(Errno.EINVAL);
			}
			Lock held = node.data.readLock();
			held.lock();
			try {
				assertNotForgotten(node);
				boolean exclusive = needsOpening(node, Messages.MODE_READ) || needsVersion(node);
				if (exclusive) {
					// a channel is swapped, and a version seeded, only under the write lock, which cannot be had while holding the read lock
					held.unlock();
					held = node.data.writeLock();
					held.lock();
					assertNotForgotten(node);
				}
				FileChannel channel = ensureOpen(node, Messages.MODE_READ);
				ByteBuffer data = ByteBuffer.allocate(request.length());
				while (data.hasRemaining() && channel.read(data, request.offset() + data.position()) >= 0) {
					// read until the buffer is full or the file ends
				}
				// after the bytes, since reading may have changed the access time
				return new ReadResponse(refresh(node, read -> {
					if (exclusive) {
						seedVersion(node, read);
					}
				}), data.flip());
			} finally {
				held.unlock();
			}
		});
	}

	private WriteResponse write(WriteRequest request) throws IOException {
		assertWritable();
		return onNode(request.nodeId(), true, node -> {
			if (request.offset() < 0) {
				throw new StatusException(Errno.EINVAL);
			}
			FileChannel channel = ensureOpen(node, Messages.MODE_WRITE);
			Node.Version start = beginChange(node);
			ByteBuffer data = request.data().duplicate();
			int length = data.remaining();
			try {
				while (data.hasRemaining()) {
					channel.write(data, request.offset() + data.position() - request.data().position());
				}
			} catch (IOException | RuntimeException e) {
				// a write that failed may have written part of its data
				recover(node, start, e);
				throw e;
			}
			long end = request.offset() + length;
			Attributes attributes = refreshAfterChange(node, last -> new Attributes(last.type(), last.mode(), Math.max(last.size(), end), last.nodeId(), last.parentId(), now(), last.accessed(), last.created(), last.generation()), read -> {
				if (start != null) {
					node.version = start.after(read, end > start.size());
				}
			});
			return new WriteResponse(length, attributes, freeSpace());
		});
	}

	private SyncResponse sync() throws IOException {
		Exception firstFailure = null;
		for (Node node : nodes.withChannel()) {
			try {
				if (!forceWithoutPathLocks(node)) {
					// the path did not resolve, or a rename through the volume moved the file while it was read: checked again under the lock set, which waits for such a rename
					onNode(node.id, false, held -> {
						FileChannel channel = held.channel;
						if (channel != null) {
							checkBeforeSave(held);
							channel.force(false);
						}
						return null;
					});
				}
			} catch (IOException | RuntimeException e) {
				// a node forgotten meanwhile had its channel closed
				if (!(node.forgotten && e instanceof StatusException)) {
					firstFailure = firstFailure != null ? firstFailure : e;
				}
			}
		}
		if (firstFailure instanceof IOException e) {
			throw e;
		} else if (firstFailure != null) {
			throw (RuntimeException) firstFailure;
		}
		return new SyncResponse(freeSpace());
	}

	/**
	 * Checks a node's file as {@link #checkBeforeSave} does and forces its channel, under the node's data lock alone. A {@code SYNC} tries this first, since path locks can be held up by a rename that waits for an open of a FIFO. The node's own rename or removal takes its data lock for writing and so waits for this method. A rename of a directory above it does not.
	 *
	 * @return {@code false} if the file's path did not resolve or changed while it was read, as when such a rename moved it, in which case nothing was checked or forced
	 */
	private boolean forceWithoutPathLocks(Node node) throws IOException {
		Lock lock = node.data.readLock();
		// waits for a close in progress; the closed channel is not forced
		lock.lock();
		try {
			FileChannel channel = node.channel;
			if (channel == null) {
				return true;
			}
			Path path = node.path;
			boolean changed;
			try {
				changed = changedBeforeSave(node, path);
			} catch (NoSuchFileException e) {
				return false;
			}
			if (!at(node, path)) {
				return false;
			}
			if (changed) {
				node.writeLost = true;
			}
			channel.force(false);
			return true;
		} finally {
			lock.unlock();
		}
	}

	/**
	 * Waits until outside changes are reported, and samples the nodes they may concern.
	 */
	private ChangesResponse changes() throws IOException {
		if (changes == null) {
			throw new StatusException(Errno.ENOTSUP);
		}
		while (true) {
			List<Attributes> sampled = new ArrayList<>();
			for (Node node : changes.next(ChangesResponse.CAPACITY)) {
				// a session that closes waits only for the sample underway
				if (changes.isClosed()) {
					throw new StatusException(Errno.EIO);
				}
				Attributes attributes = sampleChange(node);
				if (attributes != null) {
					sampled.add(attributes);
				}
			}
			if (!sampled.isEmpty()) {
				return new ChangesResponse(sampled);
			}
		}
	}

	/**
	 * @return The node's attributes as a getattr reads them, or {@code null} if the node is gone or cannot be read now. The client learns of a removal from the next request for the node.
	 */
	private @Nullable Attributes sampleChange(Node node) {
		if (node.unlinked || node.forgotten) {
			return null;
		}
		try {
			return onNode(node.id, false, held -> {
				if (held.channel != null) {
					Objects.requireNonNull(changes).sampledWhileOpen(held);
				}
				return refresh(held);
			});
		} catch (IOException e) {
			// sampled again on the next report
			return null;
		} catch (RuntimeException e) {
			FailureLog.warn(LOG, "Unable to sample node " + node.id + " for changes made outside the volume.", e);
			return null;
		}
	}

	private ReadlinkResponse readlink(ReadlinkRequest request) throws IOException {
		return onNode(request.nodeId(), false, node -> {
			if (node.unlinked) {
				throw new StatusException(Errno.ESTALE);
			}
			Attributes attributes = refresh(node);
			if (node.type != NodeType.SYMLINK) {
				throw new StatusException(Errno.EINVAL);
			}
			String target = Files.readSymbolicLink(node.path).toString();
			checkLinkTarget(target);
			return new ReadlinkResponse(attributes, target);
		});
	}

	private SymlinkResponse symlink(SymlinkRequest request) throws IOException {
		assertWritable();
		return addingEntry(request.parentId(), request.name(), (directory, link) -> symlink(request, directory, link));
	}

	private SymlinkResponse symlink(SymlinkRequest request, Node directory, Path link) throws IOException {
		Path target = link.getFileSystem().getPath(request.target());
		// checked as the backing file system spells it, since a vault's normalization can lengthen a target
		String stored = target.toString();
		checkLinkTarget(stored);
		Attributes directoryBefore = refresh(directory);
		Files.createSymbolicLink(link, target);
		return added(link, NodeType.SYMLINK, DEFAULT_FILE_MODE, utf8Length(stored), directory, directoryBefore, null, SymlinkResponse::new);
	}

	private static void checkLinkTarget(String target) throws StatusException {
		if (utf8Length(target) > MAX_LINK_TARGET_BYTES) {
			throw new StatusException(Errno.ENAMETOOLONG);
		}
	}

	private static int utf8Length(String string) {
		return string.getBytes(StandardCharsets.UTF_8).length;
	}

	/* nodes */

	/**
	 * Returns a node whose entry still exists. A removed item lives on only through its open channel, so nothing that works by path may reach it.
	 */
	private Node linked(long id) throws StatusException {
		Node node = nodes.get(id);
		if (node.unlinked) {
			throw new StatusException(Errno.ESTALE);
		}
		return node;
	}

	private Node linkedDirectory(long id) throws StatusException {
		Node node = linked(id);
		if (node.type != NodeType.DIRECTORY) {
			throw new StatusException(Errno.ENOTDIR);
		}
		return node;
	}

	private void assertWritable() throws StatusException {
		if (readOnly) {
			throw new StatusException(Errno.EROFS);
		}
	}

	private static String name(Node node) {
		return node.path.getFileName().toString();
	}

	/**
	 * @return Whether the node still has the parent and the name a request names it by, which another rename may have changed meanwhile
	 */
	private static boolean named(Node node, Node directory, String name) {
		return node.parentId == directory.id && compose(name(node)).equals(compose(name));
	}

	/* locks */

	@FunctionalInterface
	private interface NodeOperation<T> {

		T run(Node node) throws IOException;
	}

	/**
	 * @return The path a lock set for the node is built from, or {@code null} for a node that is unlinked and takes no path lock
	 */
	private static @Nullable Path pathOf(Node node) {
		return node.unlinked ? null : node.path;
	}

	/**
	 * @return Whether the node still has the path a lock set was built from
	 */
	private static boolean at(Node node, @Nullable Path path) {
		return Objects.equals(pathOf(node), path);
	}

	/**
	 * Runs an operation on the names in a directory under the read locks of its path and its entries.
	 */
	private <T> T readingDirectory(long id, NodeOperation<T> operation) throws IOException {
		while (true) {
			Node directory = linkedDirectory(id);
			Path path = directory.path;
			try (var _ = lock(readPath(path), readEntries(path))) {
				if (at(directory, path)) {
					return operation.run(directory);
				}
			}
		}
	}

	@FunctionalInterface
	private interface EntryOperation<T> {

		T run(Node directory, Path entry) throws IOException;
	}

	/**
	 * Runs an operation that adds an entry to a directory under the read lock of the directory's path, the write lock of its entries and the write lock of the new entry's path.
	 */
	private <T> T addingEntry(long directoryId, String name, EntryOperation<T> operation) throws IOException {
		while (true) {
			Node directory = linkedDirectory(directoryId);
			checkNewName(name);
			Path path = directory.path;
			Path entry = path.resolve(compose(name));
			try (var _ = lock(readPath(path), writeEntries(path), writePath(entry))) {
				if (at(directory, path)) {
					return operation.run(directory, entry);
				}
			}
		}
	}

	/**
	 * Runs an operation on one node under the locks of {@link #underPathLock}, and under its data lock.
	 */
	private <T> T onNode(long id, boolean exclusiveData, NodeOperation<T> operation) throws IOException {
		return underPathLock(id, node -> {
			try (var _ = lockData(node, exclusiveData)) {
				return operation.run(node);
			}
		});
	}

	/**
	 * Runs an operation on one node under the read locks of its path and its entries, which a node that is unlinked does without. The entries lock makes a record of a directory exclude the creates, removals and renames in it. Every node takes it, since a sample can find a directory where a file was.
	 */
	private <T> T underPathLock(long id, NodeOperation<T> operation) throws IOException {
		while (true) {
			Node node = nodes.get(id);
			Path path = pathOf(node);
			try (var _ = path != null ? lock(readPath(path), readEntries(path)) : PathLocks.Held.NONE) {
				if (at(node, path)) {
					return operation.run(node);
				}
			}
		}
	}

	private static PathLocks.Held lockData(Node node, boolean exclusive) throws StatusException {
		Lock lock = exclusive ? node.data.writeLock() : node.data.readLock();
		lock.lock();
		try {
			assertNotForgotten(node);
		} catch (StatusException e) {
			lock.unlock();
			throw e;
		}
		return lock::unlock;
	}

	/**
	 * Takes the data locks of the given nodes for writing, in ascending node id. Leaves out {@code null}.
	 */
	private static PathLocks.Held lockDataForWriting(@Nullable Node... nodes) {
		List<Lock> ordered = Stream.of(nodes).filter(Objects::nonNull).sorted(Comparator.comparingLong(node -> node.id)).map(node -> (Lock) node.data.writeLock()).toList();
		ordered.forEach(Lock::lock);
		return () -> ordered.reversed().forEach(Lock::unlock);
	}

	private static void assertNotForgotten(Node node) throws StatusException {
		if (node.forgotten) {
			throw new StatusException(Errno.ESTALE);
		}
	}

	/* names */

	/**
	 * @param path     The entry's path as the backing file system stores it
	 * @param sameName Whether the stored name is the requested one, disregarding Unicode normalization. If not, the requested name reaches the entry only as a variant the store folds onto it, or the stored name could not be told.
	 */
	private record Child(Path path, boolean sameName) {
	}

	private @Nullable Child findChild(Node directory, String name) throws IOException {
		checkName(name);
		String composed = compose(name);
		List<String> spellings = composed.equals(name) ? List.of(name) : List.of(name, composed);
		for (String spelling : spellings) {
			try {
				Path stored = storedPath(directory.path.resolve(spelling));
				return new Child(stored, compose(stored.getFileName().toString()).equals(composed));
			} catch (NoSuchFileException e) {
				// try the next spelling
			}
		}
		for (String spelling : spellings) {
			Path path = directory.path.resolve(spelling);
			try {
				readFileAttributes(path);
			} catch (NoSuchFileException e) {
				continue;
			}
			// an entry the name reaches only as a variant, whose stored name could not be told. Taken for no entry, it would be replaced by a rename onto the name.
			// A file create under the name would also answer EEXIST to a lookup that answered ENOENT, which the kernel retries without end.
			return new Child(path, false);
		}
		return null;
	}

	private static void checkName(String name) throws StatusException {
		if (name.isEmpty() || name.equals(".") || name.equals("..") || name.indexOf('/') >= 0) {
			throw new StatusException(Errno.EINVAL);
		}
	}

	private static void checkNewName(String name) throws StatusException {
		checkName(name);
		if (HiddenNames.contains(name)) {
			throw new StatusException(Errno.EPERM);
		}
	}

	private static String compose(String name) {
		return Normalizer.normalize(name, Normalizer.Form.NFC);
	}

	/**
	 * @return Whether the stored name is the requested one or a variant of it in case or Unicode normalization, as far as Java's case mappings tell
	 */
	private static boolean isSpellingOf(String stored, String name) {
		String composedStored = compose(stored);
		String composedName = compose(name);
		// the full mappings also pair names such as Straße and STRASSE, as APFS does
		return composedStored.equalsIgnoreCase(composedName) || compose(composedStored.toUpperCase(Locale.ROOT)).equals(compose(composedName.toUpperCase(Locale.ROOT)));
	}

	/**
	 * Returns the path with its last name in the case and Unicode form the backing file system stores. For a variant of a name of a file with several hard links, that can be the name of another link.
	 *
	 * @throws NoSuchFileException If there is no such entry. A store that does not check, as cryptofs, returns the path in its normal form instead.
	 */
	private Path storedPath(Path path) throws IOException {
		Path resolved;
		try {
			resolved = path.resolveSibling(toRealPath(path).getFileName());
		} catch (AccessDeniedException e) {
			// on macOS toRealPath reads every ancestor directory, which fails in and below one that may be searched but not read, as .Trashes is
			return storedPathAccordingToParent(path);
		}
		if (compose(resolved.getFileName().toString()).equals(compose(path.getFileName().toString()))) {
			return resolved;
		}
		// on macOS toRealPath can report another hard link of the file: JDK 25 for every link, JDK 27 when the requested spelling differs from the stored one. An entry stored under the requested name is taken over it.
		// Otherwise toRealPath's name is kept. For a variant the store folds, also where Java's case mappings keep the names apart, it names the file the variant reaches, which can be another of its links than the one the variant folds onto.
		Path sameName = entryStoredUnder(path);
		return sameName != null ? sameName : resolved;
	}

	/**
	 * @return The entry stored under the requested name in some Unicode normalization form, or {@code null} if there is none or the directory may not be read
	 */
	private @Nullable Path entryStoredUnder(Path path) throws IOException {
		String composed = compose(path.getFileName().toString());
		try (DirectoryStream<Path> siblings = Files.newDirectoryStream(path.getParent())) {
			for (Path sibling : siblings) {
				if (compose(sibling.getFileName().toString()).equals(composed)) {
					return path.resolveSibling(sibling.getFileName());
				}
			}
		} catch (AccessDeniedException e) {
			return null;
		} catch (DirectoryIteratorException e) {
			throw e.getCause();
		}
		return null;
	}

	private Path storedPathAccordingToParent(Path path) throws IOException {
		String name = path.getFileName().toString();
		Path differentSpelling = null;
		try (DirectoryStream<Path> siblings = Files.newDirectoryStream(path.getParent())) {
			for (Path sibling : siblings) {
				String siblingName = sibling.getFileName().toString();
				if (siblingName.equals(name)) {
					return path;
				} else if (isSpellingOf(siblingName, name)) {
					differentSpelling = sibling;
				}
			}
		} catch (AccessDeniedException e) {
			// in a directory that cannot be read, getattrlist on the entry tells its stored spelling. It is taken for a variant of the requested name or for another name of the same file.
			// Otherwise only whether the entry exists can be told, and the requested spelling is assumed.
			String stored = readStoredName(path);
			if (stored != null && (isSpellingOf(stored, name) || namesSameFile(path, stored))) {
				return path.resolveSibling(stored);
			}
			readFileAttributes(path);
			return path;
		} catch (DirectoryIteratorException e) {
			throw e.getCause();
		}
		// getattrlist names the entry the backing file system resolves the name to. A sibling Java's case mappings pair with the name can be another entry, as gross-ı.txt is for gross-i.txt beside GROẞ-I.txt.
		String stored = readStoredName(path);
		if (stored != null && namesSameFile(path, stored)) {
			return path.resolveSibling(stored);
		} else if (differentSpelling != null) {
			return path.resolveSibling(differentSpelling.getFileName());
		}
		throw new NoSuchFileException(path.toString());
	}

	/**
	 * @return Whether the entry stored under the given name in the path's directory is the file the path resolves to
	 */
	private boolean namesSameFile(Path path, String stored) {
		try {
			Object key = readFileAttributes(path).fileKey();
			return key != null && key.equals(readFileAttributes(path.resolveSibling(stored)).fileKey());
		} catch (IOException e) {
			return false;
		}
	}

	private Path storedPathOrElse(Path path) {
		try {
			return storedPath(path);
		} catch (IOException | RuntimeException e) {
			FailureLog.warn(LOG, "Unable to determine the stored name of a changed entry. Assuming the requested name.", e);
			return path;
		}
	}

	/* listings */

	/**
	 * @return "." and "..", then the names in the directory that the volume shows, in the order of their UTF-16 code units. The order must not depend on the backing store, since a listing that is taken again has to give the cookies of the first one the same meaning.
	 */
	private List<String> list(Node directory) throws IOException {
		List<String> names = new ArrayList<>();
		names.add(".");
		names.add("..");
		try (DirectoryStream<Path> stream = Files.newDirectoryStream(directory.path)) {
			for (Path child : stream) {
				String name = child.getFileName().toString();
				if (!EventLogOptOut.takes(directory.id, name) && !HiddenNames.contains(name)) {
					names.add(name);
				}
			}
		} catch (DirectoryIteratorException e) {
			throw e.getCause();
		}
		names.subList(FIRST_CHILD_INDEX, names.size()).sort(null);
		return Collections.unmodifiableList(names);
	}

	/**
	 * Deletes the entries of a directory that holds nothing but hidden files, which looks empty to the caller.
	 *
	 * @throws DirectoryNotEmptyException If the directory holds a visible entry or a hidden directory. Nothing is deleted then.
	 */
	private void deleteHiddenEntries(Path directory) throws IOException {
		List<Path> hidden = new ArrayList<>();
		try (DirectoryStream<Path> stream = Files.newDirectoryStream(directory)) {
			for (Path child : stream) {
				if (!HiddenNames.contains(child.getFileName().toString()) || readFileAttributes(child).isDirectory()) {
					throw new DirectoryNotEmptyException(directory.toString());
				}
				hidden.add(child);
			}
		} catch (DirectoryIteratorException e) {
			throw e.getCause();
		}
		for (Path child : hidden) {
			Files.delete(child);
		}
	}

	/**
	 * @return The index of the first entry a request asks for in a listing of that length. Only the cookie's index counts here: the caller has already found the listing.
	 */
	static int firstIndex(ReaddirRequest request, int listingLength) throws StatusException {
		long cookieIndex = DirectorySnapshots.indexIn(request.cookie());
		if (cookieIndex > listingLength) {
			throw new StatusException(Messages.STATUS_INVALID_COOKIE);
		}
		int index = (int) cookieIndex;
		return request.wantAttributes() ? Math.max(index, FIRST_CHILD_INDEX) : index;
	}

	/**
	 * @return The entry of that name as it is now, or {@code null} if it vanished since the listing was taken. A listing holds no types: an entry may have been replaced by one of another type since.
	 */
	private @Nullable DirectoryEntry resolve(Node directory, String name, int index, long nextCookie, boolean wantAttributes) throws IOException {
		if (index < FIRST_CHILD_INDEX) {
			// the root is its own parent here, as FSKit expects of a volume's root
			boolean self = index == 0 || directory.id == Messages.ROOT_NODE_ID;
			return new DirectoryEntry(name, NodeType.DIRECTORY, self ? directory.id : directory.parentId, nextCookie, null);
		}
		Path path = directory.path.resolve(name);
		try (var _ = locks.sample(path)) {
			BasicFileAttributes attributes = readFileAttributes(path);
			Node node = nodes.list(path, typeOf(attributes), directory);
			Attributes published = publish(node, attributes);
			return new DirectoryEntry(name, published.type(), node.id, nextCookie, wantAttributes ? published : null);
		} catch (NoSuchFileException e) {
			return null;
		}
	}

	/* channels */

	/**
	 * Ignores the node's type: a caller that holds the data lock for reading takes the write lock by this answer, and a lookup or a listing may change the type before {@link #ensureOpen} checks it.
	 */
	private static boolean needsOpening(Node node, int modes) {
		return node.channel == null || (node.modes | modes) != node.modes;
	}

	/**
	 * @return The node's channel, opened with at least the given modes. The caller holds the node's data lock, for writing if the channel may have to be opened or widened.
	 */
	private FileChannel ensureOpen(Node node, int modes) throws IOException {
		if (node.type != NodeType.FILE) {
			throw new StatusException(node.type == NodeType.DIRECTORY ? Errno.EISDIR : Errno.ENOTSUP);
		}
		if (needsOpening(node, modes)) {
			int widened = node.modes | modes;
			if (readOnly && (widened & Messages.MODE_WRITE) != 0) {
				throw new StatusException(Errno.EROFS);
			}
			if (node.unlinked) {
				// the path is gone, so a removed item is stuck with the channel it has
				throw new StatusException(Errno.EIO);
			}
			if (!nodes.isHeld(node)) {
				// a node that was only listed leaves the table whenever the listings need room, which would drop its channel unclosed
				throw new StatusException(Errno.ESTALE);
			}
			if (node.writeLost && (widened & Messages.MODE_WRITE) != 0) {
				throw new StatusException(Errno.ESTALE);
			}
			// closing the channel to swap in a wider one saves what it holds
			checkBeforeSave(node);
			// a channel cannot be upgraded in place, so open one with the widened modes and swap it in
			// read before the open, so that a file replaced in between makes a later reopen fail rather than reach the replacement
			Object fileKey = node.fileKey == null && needsFileKey(widened) ? fileKeyOrNull(node) : node.fileKey;
			FileChannel opened = openByPath(node, widened);
			FileChannel previous = node.channel;
			int previousModes = node.modes;
			nodes.setChannel(node, opened, widened, fileKey);
			if (previous != null) {
				try {
					NodeTable.close(node, previous, previousModes);
				} catch (IOException | RuntimeException e) {
					if (node.writeLost) {
						// otherwise the wider channel would take the kernel's retry of the writes the previous one lost
						closeQuietly(node, e);
					}
					throw e;
				}
			}
		}
		return node.channel;
	}

	/**
	 * @return Whether the file of a channel with these modes may be opened again by its path, for a wider channel or a temporary writer, which has to reach the file the channel is on
	 */
	private boolean needsFileKey(int modes) {
		boolean widenable = modes != (Messages.MODE_READ | Messages.MODE_WRITE);
		// a read-only mount refuses a widen to write mode before it opens anything
		return widenable && !(readOnly && (modes & Messages.MODE_READ) != 0);
	}

	/**
	 * Opens the node's file by its path. While the node has the key of its channel's file, the path must still name that file, before and after the open: a sync client may have replaced it through a rename, and an open by path would reach the replacement. A path that names another file only in between goes unnoticed, since the file an opened channel is on cannot be read from the channel.
	 *
	 * @throws StatusException With {@code ESTALE} if the path names another file than the node's channel was opened on, or if the modes include writing and the node {@link Node#writeLost lost writes}
	 */
	private FileChannel openByPath(Node node, int modes) throws IOException {
		if (node.writeLost && (modes & Messages.MODE_WRITE) != 0) {
			throw new StatusException(Errno.ESTALE);
		}
		Object expected = node.fileKey;
		if (expected == null) {
			return openChannel(node.path, openOptions(modes));
		}
		// before the open as well: closing a writable channel opened on the replacement can change it. On a vault, cryptofs sets its access time, and before 2.13.0 its modification time. Before 2.12.1 it can also write the open file's pending data into it.
		assertSameFile(node.path, expected);
		FileChannel opened = openChannel(node.path, openOptions(modes));
		try {
			// a replacement during the open may have put the channel on it
			assertSameFile(node.path, expected);
		} catch (IOException | RuntimeException e) {
			try {
				opened.close();
			} catch (IOException | RuntimeException suppressed) {
				e.addSuppressed(suppressed);
			}
			throw e;
		}
		return opened;
	}

	private void assertSameFile(Path path, Object fileKey) throws IOException {
		if (!fileKey.equals(readFileAttributes(path).fileKey())) {
			throw new StatusException(Errno.ESTALE);
		}
	}

	/**
	 * @return The key of the node's file, or {@code null} if it cannot be read, which leaves later reopens unchecked rather than failing this open
	 */
	private @Nullable Object fileKeyOrNull(Node node) {
		try {
			return readFileAttributes(node.path).fileKey();
		} catch (IOException e) {
			return null;
		} catch (RuntimeException e) {
			FailureLog.warn(LOG, "Unable to read the file key of node " + node.id + ". Opening its file without one.", e);
			return null;
		}
	}

	/**
	 * Begins a write or a change of the size or modification time of a file. It is refused if the node lost writes, or if the file {@link #changedOutside changed outside} the volume: the kernel's pages, which the change may write back, belong to the old version. Such a refusal makes the node lose writes, so that the kernel's retries are refused as well.
	 *
	 * @return The version the change starts from, or {@code null} if none is known. The node has none until the change has been applied.
	 * @throws StatusException With {@code ESTALE} if the change is refused
	 */
	private Node.@Nullable Version beginChange(Node node) throws IOException {
		if (node.writeLost) {
			throw new StatusException(Errno.ESTALE);
		}
		if (needsVersion(node)) {
			// a path that no longer resolves fails the change, and the change starts from the file as it is
			node.version = Node.Version.of(readFileAttributes(node.path));
		} else if (changedOutside(node)) {
			node.writeLost = true;
			throw new StatusException(Errno.ESTALE);
		}
		// a removed item has no path to compare, and only its open channel changes it
		Node.Version start = node.unlinked ? null : node.version;
		node.version = null;
		return start;
	}

	/**
	 * @return Whether the node's file is no longer its {@link Node#version version}, as {@link Node.Version#matches} tells
	 * @throws NoSuchFileException If the path no longer resolves, as after its directory was renamed outside: the channel still reaches the file, but whether someone changed it at its new path cannot be told
	 */
	private boolean changedOutside(Node node) throws IOException {
		Node.Version version = node.version;
		if (version == null || node.unlinked) {
			return false;
		}
		return !version.matches(Node.Version.of(readFileAttributes(node.path)));
	}

	/**
	 * @return Whether the node has a channel but no {@link Node#version version}: the channel was opened by a request that could not read the attributes afterwards, or the file could not be read after the server's last change
	 */
	private static boolean needsVersion(Node node) {
		return node.channel != null && node.version == null && !node.unlinked;
	}

	/**
	 * Gives a node whose channel has no {@link Node#version version} yet that of its file as just read: the channel was just opened, or the file could not be read after the server's last change. Called under the node's data lock for writing.
	 */
	private static void seedVersion(Node node, BasicFileAttributes read) {
		if (needsVersion(node)) {
			node.version = Node.Version.of(read);
		}
	}

	/**
	 * Gives the node the version of its file after a change that failed, possibly part way, under the key the change started from, so that a file put in its place meanwhile still counts as changed outside. Leaves it unknown if the file cannot be read.
	 *
	 * @param start The version the change started from, or {@code null} if none was known
	 * @param failure The change's failure, which takes a failed read as suppressed
	 */
	private void recover(Node node, Node.@Nullable Version start, Exception failure) {
		if (start == null) {
			return;
		}
		try {
			node.version = start.after(readFileAttributes(node.path), true);
		} catch (IOException | RuntimeException suppressed) {
			failure.addSuppressed(suppressed);
		}
	}

	/**
	 * Makes the node lose writes if its file changed outside the volume, before a channel with write mode saves what it holds. On a vault, cryptofs takes the time of the file after such a save for its own, which hides the change from a later {@link #beginChange}. A {@code SYNC} calls it under the node's data lock for reading: every request that reads {@link Node#writeLost} holds that lock for writing.
	 *
	 * @throws IOException If the file cannot be read, in which case the caller saves nothing or makes the node lose writes
	 */
	private void checkBeforeSave(Node node) throws IOException {
		if (changedBeforeSave(node, node.path)) {
			node.writeLost = true;
		}
	}

	/**
	 * @return Whether the file of a node whose channel has write mode, read at the given path, is no longer its {@link Node#version version}, as {@link Node.Version#matches} tells. Its attributes are read also while the version is not known, so that a path that no longer resolves fails the request that saves all the same.
	 */
	private boolean changedBeforeSave(Node node, Path path) throws IOException {
		if ((node.modes & Messages.MODE_WRITE) == 0 || node.unlinked) {
			return false;
		}
		Node.Version version = node.version;
		BasicFileAttributes read = readFileAttributes(path);
		return version != null && !version.matches(Node.Version.of(read));
	}

	private static Set<OpenOption> openOptions(int modes) {
		Set<OpenOption> options = new HashSet<>();
		options.add(LinkOption.NOFOLLOW_LINKS);
		if ((modes & Messages.MODE_WRITE) != 0) {
			options.add(StandardOpenOption.WRITE);
		}
		if ((modes & Messages.MODE_READ) != 0 || modes == 0) {
			options.add(StandardOpenOption.READ);
		}
		return options;
	}

	/**
	 * @return {@code true} if the file had another size
	 */
	private boolean truncateOrExpand(Node node, long size) throws IOException {
		if (node.channel != null && (node.modes & Messages.MODE_WRITE) != 0) {
			return resize(node.channel, size);
		} else if (node.unlinked) {
			throw new StatusException(Errno.EINVAL);
		} else {
			try (FileChannel channel = openByPath(node, Messages.MODE_WRITE)) {
				return resize(channel, size);
			}
		}
	}

	private static boolean resize(FileChannel channel, long size) throws IOException {
		if (channel.size() == size) {
			return false;
		}
		FileChannelUtil.truncateOrExpand(channel, size);
		return true;
	}

	/* attributes */

	@FunctionalInterface
	private interface Sample<E extends Exception> {

		Attributes take() throws E;
	}

	/**
	 * Takes a sample of a node's attributes under the sampling lock of its entry, or under the node's monitor once it is unlinked, since its path then names nothing or another entry.
	 */
	private <E extends Exception> Attributes sampled(Node node, Sample<E> sample) throws E {
		if (node.unlinked) {
			synchronized (node) {
				return sample.take();
			}
		}
		try (var _ = locks.sample(node.path)) {
			return sample.take();
		}
	}

	private Attributes refresh(Node node) throws IOException {
		return refresh(node, _ -> {});
	}

	/**
	 * @param read Receives the attributes read by path, which an unlinked node has none of
	 */
	private Attributes refresh(Node node, Consumer<BasicFileAttributes> read) throws IOException {
		return sampled(node, () -> {
			if (node.unlinked) {
				// nothing can be read by path anymore; only the size still changes, through the open channel
				Attributes last = node.attributes;
				long size = node.channel != null ? node.channel.size() : last.size();
				node.attributes = new Attributes(last.type(), last.mode(), size, last.nodeId(), last.parentId(), last.modified(), last.accessed(), last.created(), generations.incrementAndGet());
				return node.attributes;
			}
			BasicFileAttributes attributes = readFileAttributes(node.path);
			read.accept(attributes);
			return publish(node, attributes);
		});
	}

	/**
	 * Stamps attributes read under the entry's sampling lock with a generation and makes them the node's. Called under that lock.
	 */
	private Attributes publish(Node node, BasicFileAttributes attributes) {
		nodes.setType(node, typeOf(attributes));
		node.attributes = toAttributes(node, attributes, generations.incrementAndGet());
		return node.attributes;
	}

	/**
	 * Reads a node's attributes for the reply to a change that has already been applied. Such a reply must not turn into a failure, so if reading fails, the last known attributes are used.
	 *
	 * @param established Applies to the last known attributes what the change is known to have established
	 */
	private Attributes refreshAfterChange(Node node, UnaryOperator<Attributes> established) {
		return refreshAfterChange(node, established, _ -> {});
	}

	/**
	 * @param read Receives the attributes read by path, unless the node is unlinked or reading them fails
	 */
	private Attributes refreshAfterChange(Node node, UnaryOperator<Attributes> established, Consumer<BasicFileAttributes> read) {
		try {
			return refresh(node, read);
		} catch (IOException | RuntimeException e) {
			FailureLog.warn(LOG, "Unable to read the attributes of node " + node.id + " after changing it. Replying with its last known attributes.", e);
			return sampled(node, () -> {
				Timestamp now = now();
				Attributes last = node.attributes != null ? node.attributes : new Attributes(node.type, node.type == NodeType.DIRECTORY ? DEFAULT_DIRECTORY_MODE : DEFAULT_FILE_MODE, 0, node.id, node.parentId, now, now, now, 0);
				// derived from what the change established, so it is as new as a sample taken now
				node.attributes = withGeneration(established.apply(last), generations.incrementAndGet());
				return node.attributes;
			});
		}
	}

	private static Attributes withGeneration(Attributes attributes, long generation) {
		return new Attributes(attributes.type(), attributes.mode(), attributes.size(), attributes.nodeId(), attributes.parentId(), attributes.modified(), attributes.accessed(), attributes.created(), generation);
	}

	/**
	 * Reads the usable space. Its generation is drawn first, so that the sample reflects every change completed before.
	 */
	private FreeSpace sampleFreeSpace() throws IOException {
		long generation = generations.incrementAndGet();
		return new FreeSpace(readUsableSpace(), generation);
	}

	/**
	 * Samples the usable space for the reply to a change, which must not turn into a failure.
	 */
	private FreeSpace freeSpace() {
		try {
			return sampleFreeSpace();
		} catch (IOException | RuntimeException e) {
			FailureLog.warn(LOG, "Unable to read the usable space of the backing store.", e);
			return new FreeSpace(Messages.UNKNOWN_USABLE_BYTES, 0);
		}
	}

	private Attributes toAttributes(Node node, BasicFileAttributes attributes, long generation) {
		NodeType type = typeOf(attributes);
		int mode;
		if (attributes instanceof PosixFileAttributes posixAttributes) {
			mode = FileAttributesUtil.posixPermissionsToOctalMode(posixAttributes.permissions());
		} else {
			mode = type == NodeType.DIRECTORY ? DEFAULT_DIRECTORY_MODE : DEFAULT_FILE_MODE;
		}
		return new Attributes(type, mode, attributes.size(), node.id, node.parentId, timestamp(attributes.lastModifiedTime()), timestamp(attributes.lastAccessTime()), timestamp(attributes.creationTime()), generation);
	}

	private static NodeType typeOf(BasicFileAttributes attributes) {
		if (attributes.isDirectory()) {
			return NodeType.DIRECTORY;
		} else if (attributes.isSymbolicLink()) {
			return NodeType.SYMLINK;
		} else {
			return NodeType.FILE;
		}
	}

	private static Timestamp timestamp(FileTime time) {
		Instant instant = time.toInstant();
		return new Timestamp(instant.getEpochSecond(), instant.getNano());
	}

	private static FileTime fileTime(Timestamp timestamp) throws StatusException {
		// nanoseconds beyond what an int holds arrive negative
		if (timestamp.nanos() < 0 || timestamp.nanos() >= 1_000_000_000) {
			throw new StatusException(Errno.EINVAL);
		}
		try {
			return FileTime.from(Instant.ofEpochSecond(timestamp.seconds(), timestamp.nanos()));
		} catch (DateTimeException e) {
			// beyond what an Instant holds
			throw new StatusException(Errno.EINVAL);
		}
	}

	private static Timestamp now() {
		return timestamp(FileTime.from(Instant.now()));
	}

	/* seams for tests */

	/**
	 * Reports a failure that a request is answered with EIO for, although no status was meant for it.
	 */
	void reportUnexpectedFailure(Request request, Exception e) {
		FailureLog.warn(LOG, request.opcode() + " returns EIO.", e);
	}

	/**
	 * Acquires a lock set, once an operation has read the paths it builds it from.
	 */
	PathLocks.Held lock(PathLocks.Requirement... requirements) {
		return locks.lock(requirements);
	}

	Node hold(Path storedPath, NodeType type, Node parent) {
		return nodes.hold(storedPath, type, parent);
	}

	/**
	 * @return The bytes the names of the cached listings and the nodes that were only listed may take together. Called from the constructor, so an override cannot use the fields of its class.
	 */
	long listingBudget() {
		return Runtime.getRuntime().maxMemory() / 16;
	}

	/**
	 * Reads an entry's attributes without following a symbolic link.
	 */
	BasicFileAttributes readFileAttributes(Path path) throws IOException {
		if (posix) {
			return Files.readAttributes(path, PosixFileAttributes.class, LinkOption.NOFOLLOW_LINKS);
		} else {
			return Files.readAttributes(path, BasicFileAttributes.class, LinkOption.NOFOLLOW_LINKS);
		}
	}

	long readUsableSpace() throws IOException {
		return fileStore.getUsableSpace();
	}

	FileChannel openChannel(Path path, Set<? extends OpenOption> options, FileAttribute<?>... attributes) throws IOException {
		return FileChannel.open(path, options, attributes);
	}

	void move(Path source, Path target, CopyOption... options) throws IOException {
		Files.move(source, target, options);
	}

	/**
	 * Sets an entry's permissions, following a symbolic link, so the entry must not be one. The variant with {@code NOFOLLOW_LINKS} is not used because it has to open the entry, which fails for a file that may be neither read nor written and for a directory that may not be read.
	 */
	void setPermissions(Path path, Set<PosixFilePermission> permissions) throws IOException {
		Files.setPosixFilePermissions(path, permissions);
	}

	/**
	 * Sets an entry's times without following a symbolic link. A time that is {@code null} stays as it is.
	 */
	void setTimes(Path path, @Nullable FileTime modified, @Nullable FileTime accessed) throws IOException {
		Files.getFileAttributeView(path, BasicFileAttributeView.class, LinkOption.NOFOLLOW_LINKS).setTimes(modified, accessed, null);
	}

	/**
	 * Resolves a path without following any symbolic link.
	 */
	Path toRealPath(Path path) throws IOException {
		return path.toRealPath(LinkOption.NOFOLLOW_LINKS);
	}

	/**
	 * Reads the name an entry is stored under from the entry itself, without following a symbolic link.
	 *
	 * @return The name, or {@code null} if it cannot be read that way, as on Linux or on another file system than the default one
	 */
	@Nullable String readStoredName(Path path) {
		return path.getFileSystem() == FileSystems.getDefault() ? StoredNames.of(path) : null;
	}
}
