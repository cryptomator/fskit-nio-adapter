import Testing
@testable import FSKitBridge

struct HandedOutItemsTests {
	private final class Item {}

	private static let file: UInt64 = 64

	private static func record(size: UInt64 = 3, generation: UInt64) -> Attributes {
		Attributes(type: .file, mode: 0o644, size: size, nodeId: file, parentId: Messages.rootNodeId, modified: Timestamp(seconds: 100, nanos: 0), accessed: Timestamp(seconds: 100, nanos: 0), created: Timestamp(seconds: 1, nanos: 0), generation: generation)
	}

	/// Hands out the file with a record of 3 bytes at generation 10, accepting the result.
	private static func handOut(_ items: inout HandedOutItems<Item>, _ ledger: inout AttributeLedger) throws -> Item {
		try #require(items.handOut(record(generation: 10), ledger: &ledger) { item, _ in item })
	}

	/// Revokes the file after a change outside: claims its revoke, which succeeds.
	private static func revoke(_ items: inout HandedOutItems<Item>, _ item: Item) {
		items.validity.compare(record(size: 11, generation: 11), .locked)
		#expect(items.validity.claimDue().first?.item === item)
		items.validity.revokeEnded(item, nodeId: file, success: true)
	}

	@Test func anItemHandedOutFirstGetsTheNewestRecordAsWhatFSKitIsHandedAndAsItsBaseline() throws {
		var items = HandedOutItems(make: { _ in Item() })
		var ledger = AttributeLedger()
		// a listing read the grown file after the lookup did
		_ = ledger.newest(Self.record(size: 11, generation: 12))

		let (item, attributes) = try #require(items.handOut(Self.record(size: 3, generation: 11), ledger: &ledger) { item, attributes in (item, attributes) })
		items.validity.compare(Self.record(size: 11, generation: 13), .locked)

		#expect(attributes.size == 11)
		#expect(items.validity.claimDue().isEmpty)
		items.validity.compare(Self.record(size: 20, generation: 14), .locked)
		#expect(items.validity.claimDue().first?.item === item)
	}

	@Test func anItemTrackedAlreadyIsJudgedByTheRecordOfTheReply() throws {
		var items = HandedOutItems(make: { _ in Item() })
		var ledger = AttributeLedger()
		let item = try Self.handOut(&items, &ledger)
		// the file grew outside and shrank back, and a record read after the lookup hides the change
		_ = ledger.newest(Self.record(size: 3, generation: 12))

		_ = items.handOut(Self.record(size: 11, generation: 11), ledger: &ledger) { item, _ in item }

		#expect(items.validity.claimDue().first?.item === item)
	}

	@Test func aRefusedResultIsNotTracked() throws {
		var items = HandedOutItems(make: { _ in Item() })
		var ledger = AttributeLedger()
		var refused: Item?

		let result = items.handOut(Self.record(generation: 10), ledger: &ledger) { item, _ -> Item? in
			refused = item
			return nil
		}
		items.validity.compare(Self.record(size: 11, generation: 11), .locked)

		#expect(result == nil)
		#expect(items.validity.claimDue().isEmpty)
		#expect(try items.removeIfCurrent(#require(refused), nodeId: Self.file) == nil)
	}

	@Test func aRefusedResultOfAnItemTrackedAlreadyLeavesItsLookupsAndItsBaseline() throws {
		var items = HandedOutItems(make: { _ in Item() })
		var ledger = AttributeLedger()
		let item = try Self.handOut(&items, &ledger)

		// a later lookup read the file grown outside, and its result was refused
		let result = items.handOut(Self.record(size: 11, generation: 11), ledger: &ledger) { _, _ -> Item? in nil }

		#expect(result == nil)
		#expect(items.validity.claimDue().isEmpty)
		items.validity.compare(Self.record(size: 11, generation: 12), .locked)
		#expect(items.validity.claimDue().first?.item === item)
		#expect(items.removeIfCurrent(item, nodeId: Self.file) == 1)
	}

	@Test func aReclaimedItemIsNeitherTrackedNorHeldOpen() throws {
		var items = HandedOutItems(make: { _ in Item() })
		var ledger = AttributeLedger()
		let item = try Self.handOut(&items, &ledger)
		#expect(items.grant(item, nodeId: Self.file) == .grant)

		#expect(items.removeIfCurrent(item, nodeId: Self.file) == 1)
		items.validity.compare(Self.record(size: 11, generation: 11), .locked)

		#expect(items.validity.claimDue().isEmpty)
		#expect(!items.isOpen(item, nodeId: Self.file))
	}

	@Test func aRevokedItemIsRefusedWhileFSKitHoldsItOpenAndRevokedAgainOnceClosed() throws {
		var items = HandedOutItems(make: { _ in Item() })
		var ledger = AttributeLedger()
		let item = try Self.handOut(&items, &ledger)
		#expect(items.grant(item, nodeId: Self.file) == .grant)
		#expect(items.isOpen(item, nodeId: Self.file))

		Self.revoke(&items, item)

		#expect(items.admit(item, nodeId: Self.file) == .refuse)
		#expect(items.grant(item, nodeId: Self.file) == .refuse)
		items.closed(item, nodeId: Self.file)
		#expect(!items.isOpen(item, nodeId: Self.file))
		#expect(items.grant(item, nodeId: Self.file) == .revoke)
		// while that revoke runs
		#expect(items.admit(item, nodeId: Self.file) == .refuse)
	}

	@Test(arguments: [false, true], [false, true])
	func aGrantThatIsNotGrantedLeavesTheOpenStateAsItWas(revokeRunning: Bool, heldOpen: Bool) throws {
		var items = HandedOutItems(make: { _ in Item() })
		var ledger = AttributeLedger()
		let item = try Self.handOut(&items, &ledger)
		if heldOpen {
			#expect(items.grant(item, nodeId: Self.file) == .grant)
		}

		// the file changed outside while the OPEN was sent
		items.validity.compare(Self.record(size: 11, generation: 11), .locked)
		if revokeRunning {
			#expect(items.validity.claimDue().first?.item === item)
		}

		#expect(items.grant(item, nodeId: Self.file) == (revokeRunning ? .refuse : .revoke))
		#expect(items.isOpen(item, nodeId: Self.file) == heldOpen)
	}

	@Test func aCheckBeforeAnOpenIsSentDoesNotHoldTheItemOpen() throws {
		var items = HandedOutItems(make: { _ in Item() })
		var ledger = AttributeLedger()
		let item = try Self.handOut(&items, &ledger)
		#expect(items.admit(item, nodeId: Self.file) == .grant)

		Self.revoke(&items, item)

		#expect(!items.isOpen(item, nodeId: Self.file))
		#expect(items.admit(item, nodeId: Self.file) == .revoke)
	}
}
