package org.cryptomator.frontend.fskit.mount;

import org.cryptomator.frontend.fskit.BridgeSession;
import org.cryptomator.frontend.fskit.TestBridgeClient;
import org.cryptomator.frontend.fskit.fs.Errno;
import org.cryptomator.frontend.fskit.fs.HookedOperations;
import org.cryptomator.frontend.fskit.mount.ExtensionCheck.Status;
import org.cryptomator.frontend.fskit.protocol.Manifest;
import org.cryptomator.frontend.fskit.protocol.Messages;
import org.cryptomator.frontend.fskit.protocol.Messages.CreateRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.CreateResponse;
import org.cryptomator.frontend.fskit.protocol.Messages.Failure;
import org.cryptomator.frontend.fskit.protocol.Messages.GetattrRequest;
import org.cryptomator.frontend.fskit.protocol.Messages.NodeType;
import org.cryptomator.integrations.common.OperatingSystem;
import org.cryptomator.integrations.mount.Mount;
import org.cryptomator.integrations.mount.MountBuilder;
import org.cryptomator.integrations.mount.MountCapability;
import org.cryptomator.integrations.mount.MountFailedException;
import org.cryptomator.integrations.mount.MountService;
import org.cryptomator.integrations.mount.Mountpoint;
import org.cryptomator.integrations.mount.UnmountFailedException;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Assertions;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.DisplayName;
import org.junit.jupiter.api.Nested;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.Timeout;
import org.junit.jupiter.api.io.TempDir;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.CsvSource;
import org.junit.jupiter.params.provider.EnumSource;
import org.junit.jupiter.params.provider.ValueSource;
import org.mockito.Mockito;

import java.io.BufferedReader;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.InterruptedIOException;
import java.io.StringReader;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.attribute.PosixFilePermissions;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.ServiceLoader;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.CompletionStage;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

@Timeout(30)
public class FSKitMountProviderTest {

	private static final String OTHER_MOUNT = "/dev/disk3s5 on /System/Volumes/Data (apfs, local, journaled, nobrowse)";
	private static final String UMOUNT_BUSY = "umount(/mnt): Resource busy -- try 'diskutil unmount'";

	private Path fileSystemRoot;
	private Path mountPoint;

	/**
	 * What the substituted {@code /sbin/mount} prints when run without arguments.
	 */
	private final List<String> mountTable = new CopyOnWriteArrayList<>(List.of(OTHER_MOUNT));
	private final List<ProcessBuilder> commands = new CopyOnWriteArrayList<>();
	private final List<HookedOperations> operations = new CopyOnWriteArrayList<>();
	private final List<Thread> sessionThreads = new CopyOnWriteArrayList<>();
	private final List<TestBridgeClient> clients = new CopyOnWriteArrayList<>();
	private volatile CommandHandler<MountCommand> mountCommandHandler = this::mountAndConnect;
	private volatile CommandHandler<ProcessBuilder> umountCommandHandler = this::unmount;
	private volatile CommandHandler<ProcessBuilder> diskutilCommandHandler = this::diskutilUnmount;
	private volatile VolumeMountHandler volumeMountHandler = this::mountInVolumesAndConnect;
	private final List<VolumeMount> volumeMounts = new CopyOnWriteArrayList<>();
	/**
	 * Where the substituted mounter reports a volume mounted.
	 */
	private volatile Path volumePath = Path.of("/Volumes/Tresor");
	private volatile Rendezvous lastRendezvous;
	private volatile CommandHandler<ProcessBuilder> mountTableHandler = _ -> exited(0, String.join("\n", mountTable), "");
	private volatile MountCommand lastMountCommand;
	private volatile Duration sessionCloseTimeout = Duration.ofSeconds(10);
	/**
	 * Answers as for a JVM outside an app, unless a test says otherwise.
	 */
	private final ExtensionCheck extensionCheck = Mockito.mock(ExtensionCheck.class);

	private FSKitMountProvider provider;

	/**
	 * @param rendezvousDir The directory passed to {@code mount}
	 * @param port          The port in the manifest, read while the manifest still exists
	 */
	private record MountCommand(ProcessBuilder command, Path rendezvousDir, int port) {
	}

	/**
	 * @param rendezvousDir The directory passed to the mounter
	 * @param port          The port in the manifest, read while the manifest still exists
	 */
	private record VolumeMount(Path rendezvousDir, int port, boolean readOnly) {
	}

	/**
	 * The directory that either way of mounting was given last, and the port in its manifest.
	 */
	private record Rendezvous(Path dir, int port) {
	}

	@FunctionalInterface
	private interface CommandHandler<T> {

		Process start(T command) throws IOException;
	}

	@FunctionalInterface
	private interface VolumeMountHandler {

		Path mount(VolumeMount mount) throws IOException, MountFailedException;
	}

	@BeforeEach
	public void setup(@TempDir Path tmpDir) throws IOException {
		fileSystemRoot = Files.createDirectory(tmpDir.resolve("root"));
		mountPoint = Files.createDirectory(tmpDir.resolve("mnt"));
		Mockito.when(extensionCheck.embedded(Mockito.anyString())).thenReturn(Status.NOT_IN_APP);
		Mockito.when(extensionCheck.status(Mockito.anyString())).thenReturn(Status.NOT_IN_APP);
		provider = new FSKitMountProvider(this::start, (root, readOnly) -> {
			HookedOperations ops = new HookedOperations(root, readOnly);
			operations.add(ops);
			BridgeSession session = new BridgeSession(ops, sessionCloseTimeout);
			sessionThreads.add(Thread.getAllStackTraces().keySet().stream().filter(thread -> thread.getName().equals("fskit-session-" + session.port())).findFirst().orElseThrow());
			return session;
		}, extensionCheck, (_, rendezvousDir, readOnly) -> mountInVolumes(rendezvousDir, readOnly));
	}

	@AfterEach
	public void tearDown() throws IOException {
		for (TestBridgeClient client : clients) {
			client.close();
		}
	}

	/* substituted processes */

	private Process start(ProcessBuilder command) throws IOException {
		commands.add(command);
		List<String> args = command.command();
		if (args.equals(List.of("/sbin/mount"))) {
			return mountTableHandler.start(command);
		} else if (args.getFirst().equals("/sbin/mount")) {
			Path rendezvousDir = Path.of(args.get(args.size() - 2));
			lastMountCommand = new MountCommand(command, rendezvousDir, Manifest.read(rendezvousDir).port());
			lastRendezvous = new Rendezvous(rendezvousDir, lastMountCommand.port());
			return mountCommandHandler.start(lastMountCommand);
		} else if (args.getFirst().equals("/sbin/umount")) {
			return umountCommandHandler.start(command);
		} else if (args.getFirst().equals("/usr/sbin/diskutil")) {
			return diskutilCommandHandler.start(command);
		} else {
			throw new IllegalArgumentException("Unexpected command " + args);
		}
	}

	private Process mountAndConnect(MountCommand mount) throws IOException {
		clients.add(TestBridgeClient.connect(mount.rendezvousDir()));
		addToMountTable(mount);
		return exited(0, "", "");
	}

	private void addToMountTable(MountCommand mount) throws IOException {
		mountTable.add("file://" + mount.rendezvousDir() + "/ on " + mountPoint.toRealPath() + " (cryptomatorfs, local, nodev, nosuid, noowners, noatime, fskit, mounted by me)");
	}

	/**
	 * Selects its target the way {@code umount} does: the last mount whose source equals the argument, else the last one mounted at the argument, without resolving any path.
	 */
	private Process unmount(ProcessBuilder command) {
		String target = command.command().getLast();
		List<String> lastFirst = new ArrayList<>(mountTable).reversed();
		var match = lastFirst.stream().filter(line -> line.startsWith(target + " on ")).findFirst() //
				.or(() -> lastFirst.stream().filter(line -> line.contains(" on " + target + " (")).findFirst());
		if (match.isPresent()) {
			mountTable.remove(match.get());
			return exited(0, "", "");
		} else {
			return exited(1, "", "umount: " + target + ": not currently mounted");
		}
	}

	/**
	 * Unmounts the last mount at the argument. Where nothing is mounted, it fails as {@code diskutil} does there, with output that does not tell that nothing was mounted.
	 */
	private Process diskutilUnmount(ProcessBuilder command) {
		String target = command.command().getLast();
		var match = new ArrayList<>(mountTable).reversed().stream().filter(line -> line.contains(" on " + target + " (")).findFirst();
		if (match.isPresent()) {
			mountTable.remove(match.get());
			return exited(0, "Volume Tresor on disk5 unmounted", "");
		} else {
			return exited(1, "", "Unmount failed for " + target);
		}
	}

	/* substituted mounter */

	private Path mountInVolumes(Path rendezvousDir, boolean readOnly) throws MountFailedException {
		try {
			VolumeMount mount = new VolumeMount(rendezvousDir, Manifest.read(rendezvousDir).port(), readOnly);
			volumeMounts.add(mount);
			lastRendezvous = new Rendezvous(rendezvousDir, mount.port());
			return volumeMountHandler.mount(mount);
		} catch (IOException e) {
			throw new UncheckedIOException(e);
		}
	}

	private Path mountInVolumesAndConnect(VolumeMount mount) throws IOException {
		clients.add(TestBridgeClient.connect(mount.rendezvousDir()));
		return addToVolumes(mount);
	}

	private Path addToVolumes(VolumeMount mount) {
		mountTable.add("file://" + mount.rendezvousDir() + "/ on " + volumePath + " (cryptomatorfs, local, nodev, nosuid, noowners, noatime, fskit, mounted by me)");
		return volumePath;
	}

	private static Process exited(int exitCode, String stdout, String stderr) {
		try {
			Process process = Mockito.mock(Process.class);
			Mockito.when(process.waitFor(Mockito.any(Duration.class))).thenAnswer(_ -> interruptibly(true));
			Mockito.when(process.exitValue()).thenReturn(exitCode);
			Mockito.when(process.inputReader(StandardCharsets.UTF_8)).thenReturn(new BufferedReader(new StringReader(stdout)));
			Mockito.when(process.errorReader(StandardCharsets.UTF_8)).thenReturn(new BufferedReader(new StringReader(stderr)));
			Mockito.when(process.destroyForcibly()).thenReturn(process);
			return process;
		} catch (InterruptedException e) {
			throw new IllegalStateException(e);
		}
	}

	/**
	 * A process that exits only once it has been destroyed, which also ends its standard output. Like a real one, its standard error can no longer be read then.
	 */
	private static Process hanging(String stderr) {
		try {
			Process process = Mockito.mock(Process.class);
			CountDownLatch destroyed = new CountDownLatch(1);
			InputStream outputStream = new InputStream() {
				@Override
				public int read() throws IOException {
					try {
						destroyed.await();
						return -1;
					} catch (InterruptedException e) {
						throw new InterruptedIOException();
					}
				}
			};
			ClosableStream errorStream = new ClosableStream(stderr);
			Mockito.when(process.waitFor(Mockito.any(Duration.class))).thenAnswer(_ -> interruptibly(destroyed.getCount() == 0));
			Mockito.when(process.inputReader(StandardCharsets.UTF_8)).thenReturn(new BufferedReader(new InputStreamReader(outputStream, StandardCharsets.UTF_8)));
			Mockito.when(process.getErrorStream()).thenReturn(errorStream);
			Mockito.when(process.errorReader(StandardCharsets.UTF_8)).thenReturn(new BufferedReader(new InputStreamReader(errorStream, StandardCharsets.UTF_8)));
			Mockito.when(process.destroyForcibly()).thenAnswer(_ -> {
				destroyed.countDown();
				errorStream.close();
				return process;
			});
			return process;
		} catch (InterruptedException e) {
			throw new IllegalStateException(e);
		}
	}

	/**
	 * A process whose first wait is interrupted, or, {@code afterKill}, whose first wait times out and whose wait once destroyed is interrupted.
	 */
	private static Process interruptedWhileWaitedFor(boolean afterKill) {
		try {
			Process process = hanging("");
			if (afterKill) {
				Mockito.doReturn(false).doThrow(new InterruptedException()).when(process).waitFor(Mockito.any(Duration.class));
			} else {
				Mockito.doThrow(new InterruptedException()).doAnswer(_ -> interruptibly(true)).when(process).waitFor(Mockito.any(Duration.class));
			}
			return process;
		} catch (InterruptedException e) {
			throw new IllegalStateException(e);
		}
	}

	/**
	 * A process that does not exit, not even when destroyed, as one stuck in the kernel.
	 */
	private static Process unkillable() {
		try {
			Process process = hanging("");
			Mockito.when(process.waitFor(Mockito.any(Duration.class))).thenAnswer(_ -> interruptibly(false));
			return process;
		} catch (InterruptedException e) {
			throw new IllegalStateException(e);
		}
	}

	private static final class ClosableStream extends ByteArrayInputStream {

		private boolean closed;

		ClosableStream(String content) {
			super(content.getBytes(StandardCharsets.UTF_8));
		}

		@Override
		public synchronized int read(byte[] buffer, int offset, int length) {
			if (closed) {
				throw new UncheckedIOException(new IOException("Stream closed"));
			}
			return super.read(buffer, offset, length);
		}

		@Override
		public void close() {
			closed = true;
		}
	}

	/**
	 * Waits the way a real process is waited for: not at all for a thread that is interrupted.
	 */
	private static <T> T interruptibly(T result) throws InterruptedException {
		if (Thread.interrupted()) {
			throw new InterruptedException();
		}
		return result;
	}

	/* helpers */

	private String realMountPoint() {
		try {
			return mountPoint.toRealPath().toString();
		} catch (IOException e) {
			throw new UncheckedIOException(e);
		}
	}

	private MountBuilder builder() {
		return provider.forFileSystem(fileSystemRoot).setMountpoint(mountPoint).setVolumeName("Tresor");
	}

	private List<List<String>> commandsStartingWith(String executable) {
		return commands.stream().map(ProcessBuilder::command).filter(args -> args.getFirst().equals(executable) && args.size() > 1).toList();
	}

	private void assertNothingLeftBehind() {
		Assertions.assertFalse(Files.exists(lastRendezvous.dir()), "rendezvous directory exists");
		Assertions.assertThrows(IOException.class, () -> new TestBridgeClient(lastRendezvous.port()).close(), "session still listens");
		for (HookedOperations ops : operations) {
			Assertions.assertEquals(0, ops.closed.getCount(), "session still open");
		}
	}

	/**
	 * Drops the connection of the last mount's extension and waits for its session thread to end, so that the session has ended when this returns.
	 */
	private void disconnectExtension() throws IOException {
		clients.getLast().close();
		try {
			sessionThreads.getLast().join();
		} catch (InterruptedException e) {
			throw new InterruptedIOException();
		}
	}

	/**
	 * Takes the last mount off the mount table and drops its extension's connection, as when the extension ends.
	 */
	private void loseMount() throws IOException, InterruptedException {
		mountTable.removeLast();
		disconnectExtension();
	}

	private static void assertTerminated(CompletionStage<Void> terminated) {
		// a caller waiting for the end of the session can go on before the session thread has completed this stage
		Assertions.assertDoesNotThrow(() -> terminated.toCompletableFuture().get(5, TimeUnit.SECONDS), "mount not terminated normally");
	}

	private static void assertNotTerminated(CompletionStage<Void> terminated) {
		Assertions.assertFalse(terminated.toCompletableFuture().isDone(), "mount terminated");
	}

	/* tests */

	@Test
	@DisplayName("has exactly six capabilities")
	public void testCapabilities() {
		Assertions.assertEquals(Set.of(MountCapability.MOUNT_TO_EXISTING_DIR, MountCapability.MOUNT_TO_SYSTEM_CHOSEN_PATH, MountCapability.READ_ONLY, MountCapability.UNMOUNT_FORCED, MountCapability.VOLUME_NAME, MountCapability.WHEN_TERMINATED), provider.capabilities());
	}

	@ParameterizedTest(name = "os.version {0} -> {1}")
	@DisplayName("is supported from macOS 27 on")
	@CsvSource(value = {"27.0, true", "27, true", "27.1.2, true", "28.0, true", "100.0, true", "26.4, false", "26.9.9, false", "15.5, false", "10.15.7, false", "'', false", "beta, false"})
	public void testIsSupported(String osVersion, boolean expected) {
		Assertions.assertEquals(expected, FSKitMountProvider.isSupported(osVersion));
	}

	@ParameterizedTest(name = "os.version {0}, os.arch {1}")
	@DisplayName("is not supported before macOS 27 or on another architecture than aarch64, which it tells without checking for the extension")
	@CsvSource(value = {"26.4, aarch64", "27.0, x86_64", "27.0, amd64", "'', aarch64"})
	public void testIsSupportedOnSystem(String osVersion, String osArch) {
		Assertions.assertFalse(provider.isSupported(osVersion, osArch));

		Mockito.verifyNoInteractions(extensionCheck);
	}

	@ParameterizedTest(name = "{0} -> {1}")
	@DisplayName("on macOS 27 with aarch64, is supported unless the app embeds no extension for the file system type, which it tells without asking FSKit")
	@CsvSource(value = {"NOT_EMBEDDED, false", "NOT_IN_APP, true", "EMBEDDED, true", "FAILED, true"})
	public void testIsSupportedInApp(Status embedded, boolean expected) {
		Mockito.when(extensionCheck.embedded("cryptomatorfs")).thenReturn(embedded);

		Assertions.assertEquals(expected, provider.isSupported("27.0.1", "aarch64"));

		Mockito.verify(extensionCheck).embedded("cryptomatorfs");
		Mockito.verifyNoMoreInteractions(extensionCheck);
	}

	@Test
	@DisplayName("looks for the extension of the file system type from the system property")
	public void testIsSupportedForFsTypeProperty() {
		Mockito.when(extensionCheck.embedded(Mockito.anyString())).thenReturn(Status.NOT_EMBEDDED);
		Mockito.when(extensionCheck.embedded("testfs")).thenReturn(Status.EMBEDDED);
		System.setProperty("org.cryptomator.frontend.fskit.fsType", "testfs");
		try {
			Assertions.assertTrue(provider.isSupported("27.0.1", "aarch64"));
		} finally {
			System.clearProperty("org.cryptomator.frontend.fskit.fsType");
		}
	}

	@Nested
	@DisplayName("discovery")
	public class Discovery {

		@Test
		@DisplayName("the provider is registered as a MountService")
		public void testRegistration() {
			// not through IntegrationsLoader, which leaves out a provider for another operating system
			FSKitMountProviderTest.class.getModule().addUses(MountService.class);

			var registered = ServiceLoader.load(MountService.class).stream().filter(provider -> provider.type() == FSKitMountProvider.class).findFirst();

			Assertions.assertTrue(registered.isPresent());
			Assertions.assertEquals("FSKit (Experimental)", registered.get().get().displayName());
		}

		@Test
		@DisplayName("MountService.get() returns the provider exactly on macOS 27 and later")
		public void testSupportedProviders() {
			boolean expected = OperatingSystem.Value.current() == OperatingSystem.Value.MAC && FSKitMountProvider.isSupported(System.getProperty("os.version"));

			boolean found = MountService.get().anyMatch(service -> service.getClass().getName().equals(FSKitMountProvider.class.getName()));

			Assertions.assertEquals(expected, found);
		}
	}

	@Nested
	@DisplayName("builder")
	public class Builder {

		@Test
		@DisplayName("rejects a mount point that does not exist")
		public void testMissingMountPoint() {
			MountBuilder builder = provider.forFileSystem(fileSystemRoot);

			Assertions.assertThrows(IllegalArgumentException.class, () -> builder.setMountpoint(mountPoint.resolve("missing")));
		}

		@Test
		@DisplayName("rejects a mount point that is a file")
		public void testFileAsMountPoint() throws IOException {
			MountBuilder builder = provider.forFileSystem(fileSystemRoot);
			Path file = Files.createFile(mountPoint.resolve("file"));

			Assertions.assertThrows(IllegalArgumentException.class, () -> builder.setMountpoint(file));
		}
	}

	@Nested
	@DisplayName("mount")
	public class Mounting {

		@Test
		@DisplayName("passes an owner-only directory holding the manifest to the mount command")
		public void testMountCommand() throws MountFailedException, IOException, UnmountFailedException {
			List<Object> seenByMountCommand = new ArrayList<>();
			mountCommandHandler = mount -> {
				seenByMountCommand.add(PosixFilePermissions.toString(Files.getPosixFilePermissions(mount.rendezvousDir())));
				seenByMountCommand.add(PosixFilePermissions.toString(Files.getPosixFilePermissions(mount.rendezvousDir().resolve("manifest"))));
				seenByMountCommand.add(Manifest.read(mount.rendezvousDir()).volumeName());
				return mountAndConnect(mount);
			};

			try (Mount mount = builder().mount()) {
				Path rendezvousDir = lastMountCommand.rendezvousDir();
				Assertions.assertEquals(List.of("/sbin/mount", "-F", "-t", "cryptomatorfs", rendezvousDir.toString(), mountPoint.toString()), lastMountCommand.command().command());
				Assertions.assertEquals(Path.of(System.getProperty("java.io.tmpdir")), rendezvousDir.getParent());
				Assertions.assertDoesNotThrow(() -> UUID.fromString(rendezvousDir.getFileName().toString()));
				Assertions.assertEquals(List.of("rwx------", "rw-------", "Tresor"), seenByMountCommand);
				Assertions.assertEquals(Mountpoint.forPath(mountPoint), mount.getMountpoint());
				Assertions.assertTrue(Files.isDirectory(rendezvousDir));
			}
		}

		@Test
		@DisplayName("with the extension switched off, opens System Settings and fails without running a command")
		public void testExtensionSwitchedOff() {
			Mockito.when(extensionCheck.status("cryptomatorfs")).thenReturn(Status.DISABLED);
			Mockito.when(extensionCheck.openSettings()).thenReturn(true);

			ExtensionSwitchedOffException e = Assertions.assertThrowsExactly(ExtensionSwitchedOffException.class, () -> builder().mount());

			// Cryptomator matches this fully qualified name as a string
			Assertions.assertEquals("org.cryptomator.frontend.fskit.mount.ExtensionSwitchedOffException", e.getClass().getName());
			Assertions.assertTrue(e.getMessage().contains("System Settings > General > Login Items & Extensions > File System Extensions, which has been opened"), e.getMessage());
			Mockito.verify(extensionCheck).openSettings();
			Assertions.assertEquals(List.of(), commands);
			Assertions.assertEquals(List.of(), operations);
		}

		@Test
		@DisplayName("with the extension switched off and System Settings failing to open, says so")
		public void testExtensionSwitchedOffWithoutSettings() {
			Mockito.when(extensionCheck.status("cryptomatorfs")).thenReturn(Status.DISABLED);
			Mockito.when(extensionCheck.openSettings()).thenReturn(false);

			ExtensionSwitchedOffException e = Assertions.assertThrowsExactly(ExtensionSwitchedOffException.class, () -> builder().mount());

			Assertions.assertTrue(e.getMessage().contains("System Settings > General > Login Items & Extensions > File System Extensions, which could not be opened"), e.getMessage());
			Assertions.assertEquals(List.of(), commands);
		}

		@Test
		@DisplayName("asks whether the extension of the file system type from the system property is switched on")
		public void testExtensionSwitchedOffForFsTypeProperty() {
			Mockito.when(extensionCheck.status("testfs")).thenReturn(Status.DISABLED);
			System.setProperty("org.cryptomator.frontend.fskit.fsType", "testfs");
			try {
				Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

				Assertions.assertEquals(List.of(), commands);
			} finally {
				System.clearProperty("org.cryptomator.frontend.fskit.fsType");
			}
		}

		@Test
		@DisplayName("mounts once the extension has been switched on")
		public void testExtensionSwitchedOnAfterwards() throws MountFailedException, UnmountFailedException, IOException {
			Mockito.when(extensionCheck.status("cryptomatorfs")).thenReturn(Status.DISABLED, Status.ENABLED);

			Assertions.assertThrows(MountFailedException.class, () -> builder().mount());
			try (Mount _ = builder().mount()) {
				Assertions.assertEquals(List.of("/sbin/mount", "-F", "-t", "cryptomatorfs"), lastMountCommand.command().command().subList(0, 4));
			}
		}

		@ParameterizedTest
		@DisplayName("mounts without opening System Settings when the extension is not known to be switched off")
		@EnumSource(names = {"ENABLED", "NOT_REGISTERED", "NOT_IN_APP", "NOT_EMBEDDED", "FAILED"})
		public void testExtensionNotSwitchedOff(Status status) throws MountFailedException, UnmountFailedException, IOException {
			Mockito.when(extensionCheck.status("cryptomatorfs")).thenReturn(status);

			try (Mount _ = builder().mount()) {
				Assertions.assertEquals(List.of("/sbin/mount", "-F", "-t", "cryptomatorfs"), lastMountCommand.command().command().subList(0, 4));
			}
			Mockito.verify(extensionCheck, Mockito.never()).openSettings();
		}

		@Test
		@DisplayName("uses the file system type from the system property")
		public void testFsTypeProperty() throws MountFailedException, UnmountFailedException, IOException {
			System.setProperty("org.cryptomator.frontend.fskit.fsType", "testfs");
			try (Mount _ = builder().mount()) {
				Assertions.assertEquals(List.of("/sbin/mount", "-F", "-t", "testfs"), lastMountCommand.command().command().subList(0, 4));
			} finally {
				System.clearProperty("org.cryptomator.frontend.fskit.fsType");
			}
		}

		@Test
		@DisplayName("a read-only mount passes the read-only option and serves a read-only session")
		public void testReadOnly() throws MountFailedException, IOException, UnmountFailedException {
			try (Mount _ = builder().setReadOnly(true).mount()) {
				Assertions.assertEquals(List.of("/sbin/mount", "-F", "-t", "cryptomatorfs", "-o", "rdonly", lastMountCommand.rendezvousDir().toString(), mountPoint.toString()), lastMountCommand.command().command());
				Assertions.assertEquals(new Failure(Errno.EROFS), clients.getFirst().request(new CreateRequest(Messages.ROOT_NODE_ID, "file.txt", NodeType.FILE, 0644)));
			}
		}

		@Test
		@DisplayName("rejects a mount point where something is mounted and leaves that mount alone")
		public void testOccupiedMountPoint() throws IOException {
			mountTable.add("//user@server/share on " + mountPoint.toRealPath() + " (smbfs, nodev, nosuid, mounted by me)");

			Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

			Assertions.assertEquals(List.of(List.of("/sbin/mount")), commands.stream().map(ProcessBuilder::command).toList());
			Assertions.assertEquals(List.of(), operations);
		}

		@Test
		@DisplayName("refuses to mount when the mount table cannot be read")
		public void testMountTableUnreadable() {
			mountTableHandler = _ -> exited(1, "", "mount: table unavailable");

			MountFailedException e = Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

			Assertions.assertTrue(e.getMessage().contains("mount: table unavailable"), e.getMessage());
			Assertions.assertEquals(List.of(List.of("/sbin/mount")), commands.stream().map(ProcessBuilder::command).toList());
			Assertions.assertEquals(List.of(), operations);
		}

		@Test
		@DisplayName("a mount table listing that does not finish is ended and fails the mount")
		public void testMountTableListingHangs() {
			Process[] process = new Process[1];
			mountTableHandler = _ -> process[0] = hanging("");

			MountFailedException e = Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

			Assertions.assertInstanceOf(TimeoutException.class, e.getCause());
			Mockito.verify(process[0]).destroyForcibly();
			Assertions.assertEquals(List.of(List.of("/sbin/mount")), commands.stream().map(ProcessBuilder::command).toList());
			Assertions.assertEquals(List.of(), operations);
		}

		@Test
		@DisplayName("rejects an occupied mount point given through a symbolic link")
		public void testOccupiedMountPointThroughSymlink() throws IOException {
			Path link = Files.createSymbolicLink(mountPoint.resolveSibling("link"), mountPoint);
			mountTable.add("//user@server/share on " + mountPoint.toRealPath() + " (smbfs, nodev, nosuid, mounted by me)");
			MountBuilder builder = provider.forFileSystem(fileSystemRoot).setMountpoint(link);

			Assertions.assertThrows(MountFailedException.class, builder::mount);

			Assertions.assertEquals(List.of(), commandsStartingWith("/sbin/umount"));
			Assertions.assertEquals(List.of(), commandsStartingWith("/sbin/mount"));
		}

		@Test
		@DisplayName("a mount point below an occupied one, or whose path an occupied one starts with, is free")
		public void testMountPointNextToOccupiedOnes() throws IOException, MountFailedException, UnmountFailedException {
			mountTable.add("//user@server/share on " + mountPoint.toRealPath().getParent() + " (smbfs, nodev, nosuid, mounted by me)");
			mountTable.add("//user@server/share on " + mountPoint.toRealPath() + "2 (smbfs, nodev, nosuid, mounted by me)");
			mountTable.add("//user@server/share on " + mountPoint.toRealPath() + "/sub (smbfs, nodev, nosuid, mounted by me)");

			builder().mount().close();

			Assertions.assertEquals(4, mountTable.size());
		}

		@Test
		@DisplayName("the default session factory hands the read-only flag to the session")
		public void testDefaultSessionFactory() throws IOException {
			try (BridgeSession writable = FSKitMountProvider.createSession(fileSystemRoot, false); //
				 BridgeSession readOnly = FSKitMountProvider.createSession(fileSystemRoot, true); //
				 TestBridgeClient writableClient = TestBridgeClient.connect(writable.port(), writable.token()); //
				 TestBridgeClient readOnlyClient = TestBridgeClient.connect(readOnly.port(), readOnly.token())) {
				Assertions.assertEquals(new Failure(Errno.EROFS), readOnlyClient.request(new CreateRequest(Messages.ROOT_NODE_ID, "file.txt", NodeType.FILE, 0644)));
				Assertions.assertInstanceOf(CreateResponse.class, writableClient.request(new CreateRequest(Messages.ROOT_NODE_ID, "file.txt", NodeType.FILE, 0644)));
			}
		}

		@Test
		@DisplayName("a failing mount command runs no umount and reports the command's error output")
		public void testMountCommandFails() {
			mountCommandHandler = _ -> exited(69, "", "mount: Unable to invoke task");

			MountFailedException e = Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

			Assertions.assertTrue(e.getMessage().contains("mount: Unable to invoke task"), e.getMessage());
			Assertions.assertEquals(List.of(), commandsStartingWith("/sbin/umount"));
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a mount command that cannot be started leaves nothing behind")
		public void testMountCommandNotStarted() {
			mountCommandHandler = _ -> {
				throw new IOException("No such file or directory");
			};

			Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a mount command that times out is ended, and no umount runs if nothing got mounted")
		public void testMountCommandTimesOut() {
			Process[] process = new Process[1];
			mountCommandHandler = _ -> process[0] = hanging("mount: still waiting");

			MountFailedException e = Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

			Assertions.assertTrue(e.getMessage().contains("mount: still waiting"), e.getMessage());
			Mockito.verify(process[0], Mockito.atLeastOnce()).destroyForcibly();
			Assertions.assertEquals(List.of(), commandsStartingWith("/sbin/umount"));
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a mount command that times out after mounting is ended and its mount removed")
		public void testMountCommandTimesOutAfterMounting() {
			Process[] process = new Process[1];
			mountCommandHandler = mount -> {
				addToMountTable(mount);
				return process[0] = hanging("");
			};

			Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

			Mockito.verify(process[0], Mockito.atLeastOnce()).destroyForcibly();
			Assertions.assertEquals(List.of(List.of("/sbin/umount", "-f", "--", realMountPoint())), commandsStartingWith("/sbin/umount"));
			Assertions.assertEquals(List.of(OTHER_MOUNT), mountTable);
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a mount command that does not end when killed is given up on, and its mount is still removed")
		public void testMountCommandSurvivesKill() throws Throwable {
			mountCommandHandler = mount -> {
				addToMountTable(mount);
				return unkillable();
			};

			String log = LogCapture.of(() -> Assertions.assertThrows(MountFailedException.class, () -> builder().mount()));

			Assertions.assertTrue(log.contains("`mount` did not end within"), log);
			Assertions.assertEquals(List.of(List.of("/sbin/umount", "-f", "--", realMountPoint())), commandsStartingWith("/sbin/umount"));
			Assertions.assertEquals(List.of(OTHER_MOUNT), mountTable);
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a mount whose extension disconnects before the mount returns fails, is removed and logs no warning or error")
		public void testDisconnectedWhileMounting() throws Throwable {
			mountCommandHandler = mount -> {
				Process mounted = mountAndConnect(mount);
				disconnectExtension();
				return mounted;
			};

			String log = LogCapture.of(() -> Assertions.assertThrows(MountFailedException.class, () -> builder().mount()));

			Assertions.assertTrue(log.lines().noneMatch(line -> line.contains(" WARN ") || line.contains(" ERROR ")), log);
			Assertions.assertEquals(List.of(List.of("/sbin/umount", "-f", "--", realMountPoint())), commandsStartingWith("/sbin/umount"));
			Assertions.assertEquals(List.of(OTHER_MOUNT), mountTable);
			assertNothingLeftBehind();
		}

		@ParameterizedTest(name = "interrupted after the kill: {0}")
		@DisplayName("an interrupted mount is cleaned up all the same, also when the wait for the killed mount command is interrupted, and the thread stays interrupted")
		@ValueSource(booleans = {false, true})
		public void testInterruptedWhileMounting(boolean afterKill) throws InterruptedException {
			mountCommandHandler = mount -> {
				addToMountTable(mount);
				return interruptedWhileWaitedFor(afterKill);
			};

			try {
				Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

				Assertions.assertTrue(Thread.currentThread().isInterrupted());
			} finally {
				Thread.interrupted();
			}
			Assertions.assertEquals(List.of(List.of("/sbin/umount", "-f", "--", realMountPoint())), commandsStartingWith("/sbin/umount"));
			Assertions.assertEquals(List.of(OTHER_MOUNT), mountTable);
			Assertions.assertTrue(operations.getFirst().closed.await(10, TimeUnit.SECONDS));
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("when the mount of a failed attempt cannot be removed, the session and the rendezvous directory still go")
		public void testForcedUnmountFailsAfterFailure() {
			mountCommandHandler = mount -> {
				addToMountTable(mount);
				return exited(0, "", "");
			};
			umountCommandHandler = _ -> exited(1, "", UMOUNT_BUSY);

			Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

			Assertions.assertEquals(List.of(List.of("/sbin/umount", "-f", "--", realMountPoint())), commandsStartingWith("/sbin/umount"));
			Assertions.assertEquals(2, mountTable.size());
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a mount by someone else that appears at the mount point is left alone")
		public void testForeignMountAfterFailure() throws IOException {
			String foreignMount = "file:///somewhere/else/ on " + mountPoint.toRealPath() + " (cryptomatorfs, local, fskit)";
			mountCommandHandler = _ -> {
				mountTable.add(foreignMount);
				return exited(1, "", "mount: failed");
			};

			Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

			Assertions.assertEquals(List.of(), commandsStartingWith("/sbin/umount"));
			Assertions.assertTrue(mountTable.contains(foreignMount));
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a mount command that succeeds without the extension connecting has its mount removed")
		public void testNoHandshake() {
			mountCommandHandler = mount -> {
				addToMountTable(mount);
				return exited(0, "", "");
			};

			Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

			Assertions.assertEquals(List.of(List.of("/sbin/umount", "-f", "--", realMountPoint())), commandsStartingWith("/sbin/umount"));
			Assertions.assertEquals(List.of(OTHER_MOUNT), mountTable);
			assertNothingLeftBehind();
		}
	}

	@Nested
	@DisplayName("unmount")
	public class Unmounting {

		@Test
		@DisplayName("unmount runs umount on the resolved mount point, closes the session, deletes the rendezvous directory and terminates the mount")
		public void testUnmount() throws MountFailedException, UnmountFailedException, IOException {
			Mount mount = builder().mount();
			CompletionStage<Void> terminated = mount.whenTerminated();
			assertNotTerminated(terminated);

			mount.unmount();

			Assertions.assertEquals(List.of("/sbin/umount", "--", realMountPoint()), commands.getLast().command());
			assertNothingLeftBehind();
			assertTerminated(terminated);

			mount.close();
			Assertions.assertEquals(1, commandsStartingWith("/sbin/umount").size());
		}

		@Test
		@DisplayName("a volume mounted through a symbolic link is unmounted by its resolved mount point")
		public void testUnmountThroughSymlink() throws MountFailedException, UnmountFailedException, IOException {
			Path link = Files.createSymbolicLink(mountPoint.resolveSibling("link"), mountPoint);
			Mount mount = provider.forFileSystem(fileSystemRoot).setMountpoint(link).mount();

			mount.unmount();

			Assertions.assertEquals(List.of("/sbin/umount", "--", realMountPoint()), commands.getLast().command());
			Assertions.assertEquals(List.of(OTHER_MOUNT), mountTable);
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a volume whose source is named like the mount point's last name is left alone")
		public void testSourceNamedLikeMountPoint() throws MountFailedException, UnmountFailedException {
			String namedLikeMountPoint = "mnt on /Volumes/elsewhere (somefs, local, mounted by me)";
			mountTable.add(namedLikeMountPoint);
			Mount mount = builder().mount();

			mount.unmount();

			Assertions.assertEquals(List.of(OTHER_MOUNT, namedLikeMountPoint), mountTable);
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("unmountForced runs umount -f")
		public void testUnmountForced() throws MountFailedException, UnmountFailedException, IOException {
			Mount mount = builder().mount();

			mount.unmountForced();

			Assertions.assertEquals(List.of("/sbin/umount", "-f", "--", realMountPoint()), commands.getLast().command());
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("close force-unmounts a volume that is still mounted")
		public void testClose() throws MountFailedException, UnmountFailedException, IOException {
			builder().mount().close();

			Assertions.assertEquals(List.of(List.of("/sbin/umount", "-f", "--", realMountPoint())), commandsStartingWith("/sbin/umount"));
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a volume that someone else unmounted is not unmounted again, and what is mounted in its place is left alone")
		public void testUnmountedBySomeoneElse() throws MountFailedException, UnmountFailedException, IOException {
			Mount mount = builder().mount();
			String foreignMount = "file:///somewhere/else/ on " + mountPoint.toRealPath() + " (cryptomatorfs, local, fskit)";
			mountTable.removeLast();
			mountTable.add(foreignMount);

			mount.unmountForced();

			Assertions.assertEquals(List.of(), commandsStartingWith("/sbin/umount"));
			Assertions.assertEquals(List.of(OTHER_MOUNT, foreignMount), mountTable);
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("while something else is mounted on top of the volume, unmounting fails and leaves both mounted")
		public void testUnmountBelowAnotherMount() throws MountFailedException, IOException, UnmountFailedException {
			String onTop = "//user@server/share on " + realMountPoint() + " (smbfs, nodev, nosuid, mounted by me)";
			try (Mount mount = builder().mount()) {
				mountTable.add(onTop);

				Assertions.assertThrows(UnmountFailedException.class, mount::unmountForced);

				Assertions.assertEquals(List.of(), commandsStartingWith("/sbin/umount"));
				Assertions.assertEquals(3, mountTable.size());
				Assertions.assertTrue(Files.isDirectory(lastMountCommand.rendezvousDir()));
				Assertions.assertFalse(clients.getFirst().request(new GetattrRequest(Messages.ROOT_NODE_ID)) instanceof Failure);
				mountTable.remove(onTop);
			}
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a volume that someone else unmounts while umount starts counts as unmounted")
		public void testUnmountedConcurrently() throws MountFailedException, UnmountFailedException {
			Mount mount = builder().mount();
			umountCommandHandler = _ -> exited(1, "", "umount: " + realMountPoint() + ": not currently mounted");

			mount.unmount();

			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("mounts and unmounts at a mount point whose name contains a parenthesis")
		public void testMountPointWithParenthesis() throws IOException, MountFailedException, UnmountFailedException {
			mountPoint = Files.createDirectory(mountPoint.resolveSibling("My Vault (1)"));
			Mount mount = builder().mount();

			mount.unmount();

			Assertions.assertEquals(List.of(List.of("/sbin/umount", "--", realMountPoint())), commandsStartingWith("/sbin/umount"));
			Assertions.assertEquals(List.of(OTHER_MOUNT), mountTable);
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("when the mount table cannot be read, unmounting fails and keeps the session and the rendezvous directory")
		public void testUnmountWithUnreadableMountTable() throws MountFailedException, IOException, UnmountFailedException {
			try (Mount mount = builder().mount()) {
				CommandHandler<ProcessBuilder> readable = mountTableHandler;
				mountTableHandler = _ -> exited(1, "", "mount: table unavailable");

				Assertions.assertThrows(UnmountFailedException.class, mount::unmountForced);

				Assertions.assertEquals(List.of(), commandsStartingWith("/sbin/umount"));
				Assertions.assertTrue(Files.isDirectory(lastMountCommand.rendezvousDir()));
				Assertions.assertFalse(clients.getFirst().request(new GetattrRequest(Messages.ROOT_NODE_ID)) instanceof Failure);
				mountTableHandler = readable;
			}
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a failing umount keeps the session and the rendezvous directory")
		public void testUmountFails() throws MountFailedException, IOException, UnmountFailedException {
			try (Mount mount = builder().mount()) {
				umountCommandHandler = _ -> exited(1, "", UMOUNT_BUSY);

				Assertions.assertThrows(UnmountFailedException.class, mount::unmount);

				Assertions.assertTrue(Files.isDirectory(lastMountCommand.rendezvousDir()));
				Assertions.assertFalse(clients.getFirst().request(new GetattrRequest(Messages.ROOT_NODE_ID)) instanceof Failure);
				umountCommandHandler = FSKitMountProviderTest.this::unmount;
			}
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a umount that times out is ended and keeps the session and the rendezvous directory")
		public void testUmountTimesOut() throws MountFailedException, IOException, UnmountFailedException {
			try (Mount mount = builder().mount()) {
				Process[] process = new Process[1];
				umountCommandHandler = _ -> process[0] = hanging("");

				Assertions.assertThrows(UnmountFailedException.class, mount::unmount);

				Mockito.verify(process[0]).destroyForcibly();
				Assertions.assertTrue(Files.isDirectory(lastMountCommand.rendezvousDir()));
				Assertions.assertFalse(clients.getFirst().request(new GetattrRequest(Messages.ROOT_NODE_ID)) instanceof Failure);
				umountCommandHandler = FSKitMountProviderTest.this::unmount;
			}
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a volume that goes away without an unmount, as when its extension ends, terminates the mount")
		public void testGoneWithoutUnmount() throws Throwable {
			Mount mount = builder().mount();
			CompletionStage<Void> terminated = mount.whenTerminated();

			loseMount();

			assertTerminated(terminated);
			mount.unmount();
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a failing umount leaves the mount running, and a volume that goes away afterwards terminates it")
		public void testGoneAfterUmountFails() throws Throwable {
			Mount mount = builder().mount();
			CompletionStage<Void> terminated = mount.whenTerminated();
			umountCommandHandler = _ -> exited(1, "", UMOUNT_BUSY);
			Assertions.assertThrows(UnmountFailedException.class, mount::unmount);
			assertNotTerminated(terminated);

			loseMount();

			assertTerminated(terminated);
			mount.unmount();
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a session that ends during a failing umount terminates the mount")
		public void testEndedDuringFailingUmount() throws Throwable {
			Mount mount = builder().mount();
			CompletionStage<Void> terminated = mount.whenTerminated();
			umountCommandHandler = _ -> {
				disconnectExtension();
				return exited(1, "", UMOUNT_BUSY);
			};

			Assertions.assertThrows(UnmountFailedException.class, mount::unmount);

			assertTerminated(terminated);
			umountCommandHandler = FSKitMountProviderTest.this::unmount;
			mount.unmount();
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a volume whose session ends while it stays mounted terminates the mount")
		public void testDisconnectedWhileMounted() throws Throwable {
			Mount mount = builder().mount();
			CompletionStage<Void> terminated = mount.whenTerminated();

			disconnectExtension();

			assertTerminated(terminated);
			mount.unmount();
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("an unmount, during which the extension disconnects before the session is closed, logs no warning or error and terminates the mount")
		public void testUnmountQuietly() throws Throwable {
			Mount mount = builder().mount();
			CompletionStage<Void> terminated = mount.whenTerminated();
			umountCommandHandler = command -> {
				disconnectExtension();
				return unmount(command);
			};

			String log = LogCapture.of(mount::unmount);

			Assertions.assertTrue(log.lines().noneMatch(line -> line.contains(" WARN ") || line.contains(" ERROR ")), log);
			assertTerminated(terminated);
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a caller cannot complete the termination stage of a running mount")
		public void testTerminationOnlyByTheSession() throws Throwable {
			Mount mount = builder().mount();
			CompletionStage<Void> terminated = mount.whenTerminated();

			terminated.toCompletableFuture().complete(null);
			mount.whenTerminated().toCompletableFuture().completeExceptionally(new IOException("not ended"));

			assertNotTerminated(terminated);
			assertNotTerminated(mount.whenTerminated());
			mount.unmount();
			assertTerminated(terminated);
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("while an operation is running in the backend, unmounting fails, keeps the rendezvous directory and does not terminate the mount; once the operation has returned, the mount terminates and a retry succeeds")
		public void testUnmountWithOutstandingCleanup() throws MountFailedException, IOException, InterruptedException, UnmountFailedException {
			sessionCloseTimeout = Duration.ofMillis(300);
			Mount mount = builder().mount();
			CompletionStage<Void> terminated = mount.whenTerminated();
			CountDownLatch entered = new CountDownLatch(1);
			CountDownLatch release = new CountDownLatch(1);
			operations.getFirst().beforeReadingAttributes = HookedOperations.blocking(entered, release);
			clients.getFirst().send(new GetattrRequest(Messages.ROOT_NODE_ID));
			Assertions.assertTrue(entered.await(5, TimeUnit.SECONDS));

			Assertions.assertThrows(UnmountFailedException.class, mount::unmountForced);

			Assertions.assertEquals(List.of(OTHER_MOUNT), mountTable);
			Assertions.assertTrue(Files.isDirectory(lastMountCommand.rendezvousDir()));
			assertNotTerminated(terminated);

			release.countDown();
			Assertions.assertTrue(operations.getFirst().closed.await(10, TimeUnit.SECONDS));
			assertTerminated(terminated);
			mount.unmountForced();

			Assertions.assertEquals(1, commandsStartingWith("/sbin/umount").size());
			Assertions.assertFalse(Files.exists(lastMountCommand.rendezvousDir()));
			mount.close();
			Assertions.assertEquals(1, commandsStartingWith("/sbin/umount").size());
		}
	}

	@Nested
	@DisplayName("without a mount point")
	public class SystemChosenPath {

		@BeforeEach
		public void setup() {
			Mockito.when(extensionCheck.status(Mockito.anyString())).thenReturn(Status.ENABLED);
		}

		private MountBuilder builder() {
			return provider.forFileSystem(fileSystemRoot).setVolumeName("Tresor");
		}

		private List<List<String>> diskutilCommands() {
			return commandsStartingWith("/usr/sbin/diskutil");
		}

		@Test
		@DisplayName("mounts through FSKit at the path it reports, and serves the session there")
		public void testMount() throws MountFailedException, UnmountFailedException, IOException {
			volumePath = Path.of("/Volumes/Tresor 1");

			try (Mount mount = builder().mount()) {
				Assertions.assertEquals(Mountpoint.forPath(volumePath), mount.getMountpoint());
				Assertions.assertEquals(List.of(new VolumeMount(lastRendezvous.dir(), lastRendezvous.port(), false)), volumeMounts);
				Assertions.assertEquals(Path.of(System.getProperty("java.io.tmpdir")), lastRendezvous.dir().getParent());
				Assertions.assertEquals("Tresor", Manifest.read(lastRendezvous.dir()).volumeName());
				Assertions.assertEquals(List.of(), commandsStartingWith("/sbin/mount"));
				Assertions.assertFalse(clients.getFirst().request(new GetattrRequest(Messages.ROOT_NODE_ID)) instanceof Failure);
			}
		}

		@Test
		@DisplayName("a read-only mount asks FSKit for one and serves a read-only session")
		public void testReadOnly() throws MountFailedException, UnmountFailedException, IOException {
			try (Mount _ = builder().setReadOnly(true).mount()) {
				Assertions.assertTrue(volumeMounts.getLast().readOnly());
				Assertions.assertEquals(new Failure(Errno.EROFS), clients.getFirst().request(new CreateRequest(Messages.ROOT_NODE_ID, "file.txt", NodeType.FILE, 0644)));
			}
		}

		@ParameterizedTest
		@DisplayName("outside an app or in one without the extension, fails before anything is started and asks for a mount point")
		@EnumSource(names = {"NOT_IN_APP", "NOT_EMBEDDED"})
		public void testWithoutEmbeddedExtension(Status status) {
			Mockito.when(extensionCheck.status("cryptomatorfs")).thenReturn(status);

			MountFailedException e = Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

			Assertions.assertTrue(e.getMessage().contains("Set a mount point"), e.getMessage());
			Assertions.assertEquals(List.of(), volumeMounts);
			Assertions.assertEquals(List.of(), operations);
			Assertions.assertEquals(List.of(), commands);
		}

		@ParameterizedTest
		@DisplayName("mounts when the app embeds the extension but FSKit does not list it or could not be asked, and leaves the answer to FSKit")
		@EnumSource(names = {"NOT_REGISTERED", "FAILED"})
		public void testExtensionNotKnownToBeSwitchedOn(Status status) throws MountFailedException, UnmountFailedException, IOException {
			Mockito.when(extensionCheck.status("cryptomatorfs")).thenReturn(status);

			try (Mount _ = builder().mount()) {
				Assertions.assertEquals(1, volumeMounts.size());
			}
		}

		@Test
		@DisplayName("with the extension switched off, fails before FSKit is asked to mount")
		public void testExtensionSwitchedOff() {
			Mockito.when(extensionCheck.status("cryptomatorfs")).thenReturn(Status.DISABLED);

			Assertions.assertThrowsExactly(ExtensionSwitchedOffException.class, () -> builder().mount());

			Assertions.assertEquals(List.of(), volumeMounts);
			Assertions.assertEquals(List.of(), operations);
		}

		@Test
		@DisplayName("a failing FSKit mount reports its failure, runs no unmount and leaves nothing behind")
		public void testMounterFails() {
			volumeMountHandler = _ -> {
				throw new MountFailedException("FSKit did not mount within 30000 ms");
			};

			MountFailedException e = Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

			Assertions.assertEquals("FSKit did not mount within 30000 ms", e.getMessage());
			Assertions.assertEquals(List.of(), diskutilCommands());
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a volume FSKit mounted without the extension connecting is unmounted by force")
		public void testNoHandshake() {
			volumeMountHandler = FSKitMountProviderTest.this::addToVolumes;

			MountFailedException e = Assertions.assertThrows(MountFailedException.class, () -> builder().mount());

			Assertions.assertTrue(e.getMessage().contains("FSKit succeeded, but the extension did not connect"), e.getMessage());
			Assertions.assertEquals(List.of(List.of("/usr/sbin/diskutil", "unmount", "force", volumePath.toString())), diskutilCommands());
			Assertions.assertEquals(List.of(OTHER_MOUNT), mountTable);
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("unmount runs diskutil unmount, closes the session and deletes the rendezvous directory")
		public void testUnmount() throws MountFailedException, UnmountFailedException {
			Mount mount = builder().mount();

			mount.unmount();

			Assertions.assertEquals(List.of(List.of("/usr/sbin/diskutil", "unmount", volumePath.toString())), diskutilCommands());
			Assertions.assertEquals(List.of(), commandsStartingWith("/sbin/umount"));
			Assertions.assertEquals(List.of(OTHER_MOUNT), mountTable);
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("unmountForced runs diskutil unmount force")
		public void testUnmountForced() throws MountFailedException, UnmountFailedException {
			Mount mount = builder().mount();

			mount.unmountForced();

			Assertions.assertEquals(List.of(List.of("/usr/sbin/diskutil", "unmount", "force", volumePath.toString())), diskutilCommands());
			Assertions.assertEquals(List.of(OTHER_MOUNT), mountTable);
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a failing diskutil counts as success once the volume is gone from the mount table")
		public void testUnmountedConcurrently() throws MountFailedException, UnmountFailedException {
			Mount mount = builder().mount();
			diskutilCommandHandler = _ -> {
				mountTable.removeLast();
				return exited(1, "", "Unmount failed for " + volumePath);
			};

			mount.unmount();

			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a failing diskutil, with the volume still mounted, keeps the session and the rendezvous directory")
		public void testDiskutilFails() throws MountFailedException, IOException, UnmountFailedException {
			try (Mount mount = builder().mount()) {
				diskutilCommandHandler = _ -> exited(1, "", "Unmount failed for " + volumePath);

				Assertions.assertThrows(UnmountFailedException.class, mount::unmount);

				Assertions.assertTrue(Files.isDirectory(lastRendezvous.dir()));
				Assertions.assertFalse(clients.getFirst().request(new GetattrRequest(Messages.ROOT_NODE_ID)) instanceof Failure);
				diskutilCommandHandler = FSKitMountProviderTest.this::diskutilUnmount;
			}
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("while something else is mounted on top of the volume, unmounting fails without running diskutil")
		public void testUnmountBelowAnotherMount() throws MountFailedException, IOException, UnmountFailedException {
			String onTop = "//user@server/share on " + volumePath + " (smbfs, nodev, nosuid, mounted by me)";
			try (Mount mount = builder().mount()) {
				mountTable.add(onTop);

				Assertions.assertThrows(UnmountFailedException.class, mount::unmountForced);

				Assertions.assertEquals(List.of(), diskutilCommands());
				Assertions.assertEquals(3, mountTable.size());
				mountTable.remove(onTop);
			}
			assertNothingLeftBehind();
		}

		@Test
		@DisplayName("a volume that goes away without an unmount terminates the mount, and unmounting runs no diskutil, since the system removed it")
		public void testGoneWithoutUnmount() throws Throwable {
			Mount mount = builder().mount();
			CompletionStage<Void> terminated = mount.whenTerminated();

			loseMount();

			assertTerminated(terminated);
			mount.unmount();
			Assertions.assertEquals(List.of(), diskutilCommands());
			assertNothingLeftBehind();
		}
	}
}
