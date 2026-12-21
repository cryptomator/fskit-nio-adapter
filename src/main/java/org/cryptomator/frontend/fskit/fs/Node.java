package org.cryptomator.frontend.fskit.fs;

import org.cryptomator.frontend.fskit.protocol.Messages.Attributes;
import org.cryptomator.frontend.fskit.protocol.Messages.NodeType;
import org.jetbrains.annotations.Nullable;

import java.nio.channels.FileChannel;
import java.nio.file.Path;
import java.nio.file.attribute.BasicFileAttributes;
import java.nio.file.attribute.FileTime;
import java.time.Duration;
import java.util.Objects;
import java.util.concurrent.locks.ReentrantReadWriteLock;

/**
 * One entry of the backing file system, as known to the kernel.
 * <p>
 * {@link NodeTable} changes {@link #path}, {@link #parentId}, {@link #type}, {@link #unlinked}, {@link #forgotten} and {@link #lookups} under its monitor. {@link #path}, {@link #parentId} and {@link #unlinked} change through a rename or a removal only under that operation's write lock on the node's path. Every operation on the node checks {@link #path} and {@link #unlinked} again once it holds its own lock set, and {@code REMOVE} and {@code RENAME} check {@link #parentId} as well. {@link #type} follows every published sample. {@link #channel}, {@link #modes}, {@link #fileKey}, {@link #version} and {@link #writeLost} are guarded by {@link #data}, {@link #attributes} by the entry's sampling lock, or by the node's monitor once it is {@link #unlinked}.
 */
final class Node {

	final long id;
	volatile long parentId;
	/**
	 * The entry's path as the backing file system stores it. Stale once {@link #unlinked}.
	 */
	volatile Path path;
	volatile NodeType type;
	/**
	 * How many successful {@code LOOKUP}, {@code CREATE} and {@code SYMLINK} responses named this node and are not forgotten yet. Only {@code FORGET} removes a node that has any.
	 */
	long lookups;
	volatile boolean unlinked;
	/**
	 * Whether the node is gone from the table, so that its id is unknown from then on.
	 */
	volatile boolean forgotten;
	volatile @Nullable Attributes attributes;
	/**
	 * Held for reading by operations that use the channel, for writing by those that open, close or replace it or write through it.
	 */
	final ReentrantReadWriteLock data = new ReentrantReadWriteLock();
	/**
	 * Set and closed through {@link NodeTable}, which keeps track of the nodes that have one.
	 */
	@Nullable FileChannel channel;
	/**
	 * The modes {@link #channel} was opened with.
	 */
	int modes;
	/**
	 * The {@link java.nio.file.attribute.BasicFileAttributes#fileKey() key} the file at {@link #path} had when {@link #channel} was first opened, or {@code null} if it is not known. Needed only while the file may be opened again by its path, for a wider channel or a temporary writer.
	 */
	@Nullable Object fileKey;
	/**
	 * The file as the server last saw it while it has a {@link #channel}: as it was when the channel was opened, or after the server's own last write or change of its size or modification time. {@code null} if it is not known, as after the server's own change whose attributes could not be read, and while such a change is applied.
	 */
	@Nullable Version version;
	/**
	 * Whether the node lost writes. That happens when
	 * <ul>
	 * <li>a writable {@link #channel} failed to close, which can lose what was written through it,</li>
	 * <li>a write or a change of the size or modification time was refused, since the file had changed outside the volume since its {@link #version},</li>
	 * <li>the file was found changed before a writable channel saved what it held, or</li>
	 * <li>the file could not be read before such a channel was closed.</li>
	 * </ul>
	 * The kernel writes that data again. So until the node is forgotten, or an entry is created at its path, its file is neither written nor opened by its path for writing, since the data would be saved over whatever the file holds by then. On a vault, that can be a version changed in place.
	 */
	boolean writeLost;

	Node(long id, long parentId, Path path, NodeType type) {
		this.id = id;
		this.parentId = parentId;
		this.path = path;
		this.type = type;
	}

	/**
	 * What tells a version of a file from another: a change in place moves its size or modification time, and a replacement through a rename its key. A change in place that keeps the size and sets the time back to less than a microsecond from the old one goes unnoticed.
	 */
	record Version(long size, FileTime modified, @Nullable Object fileKey) {

		private static final Duration SAME_TIME = Duration.ofNanos(1000);

		static Version of(BasicFileAttributes attributes) {
			return new Version(attributes.size(), attributes.lastModifiedTime(), attributes.fileKey());
		}

		/**
		 * @param sizeChanged Whether the change may have set the size, which is then taken from the attributes as well
		 * @return This version moved by a change the server made, as the attributes read after it show
		 */
		Version after(BasicFileAttributes attributes, boolean sizeChanged) {
			return new Version(sizeChanged ? attributes.size() : size, attributes.lastModifiedTime(), fileKey);
		}

		/**
		 * iCloud Drive moves a file's modification time by up to about 120 ns when it downloads the file again, see {@code protocol/PROTOCOL.md}. Agrees with the extension's {@code Timestamp.isWithinMicrosecond}.
		 *
		 * @return Whether the other version is this one: of the same size and key, with modification times less than a microsecond apart
		 */
		boolean matches(Version other) {
			return size == other.size && Objects.equals(fileKey, other.fileKey) && Duration.between(modified.toInstant(), other.modified.toInstant()).abs().compareTo(SAME_TIME) < 0;
		}
	}
}
