import Testing
@testable import FSKitBridge

struct ItemTableTests {
	private final class Item {
		let nodeId: UInt64

		init(nodeId: UInt64) {
			self.nodeId = nodeId
		}
	}

	@Test func oneInstancePerNodeIdWithItsLookupsCounted() throws {
		var table = ItemTable(make: Item.init(nodeId:))
		let first = try #require(table.handOut(64) { $0 })
		let second = try #require(table.handOut(64) { $0 })
		let other = try #require(table.handOut(65) { $0 })

		#expect(first === second)
		#expect(first.nodeId == 64)
		#expect(other.nodeId == 65)
		#expect(table.removeIfCurrent(first, nodeId: 64) == 2)
		#expect(table.removeIfCurrent(other, nodeId: 65) == 1)
	}

	@Test func anInstanceThatALaterLookupReplacedIsNotRemoved() throws {
		var table = ItemTable(make: Item.init(nodeId:))
		let reclaimed = try #require(table.handOut(64) { $0 })
		#expect(table.removeIfCurrent(reclaimed, nodeId: 64) == 1)
		let replacement = try #require(table.handOut(64) { $0 })

		#expect(table.removeIfCurrent(reclaimed, nodeId: 64) == nil)
		#expect(table.removeIfCurrent(replacement, nodeId: 64) == 1)
	}

	@Test func aRefusedResultCountsNoLookup() throws {
		var table = ItemTable(make: Item.init(nodeId:))
		let held = try #require(table.handOut(64) { $0 })
		var refused: Item?

		#expect(table.handOut(64) { _ -> Item? in nil } == nil)
		#expect(table.handOut(65) { item -> Item? in
			refused = item
			return nil
		} == nil)

		#expect(table.removeIfCurrent(held, nodeId: 64) == 1)
		#expect(try table.removeIfCurrent(#require(refused), nodeId: 65) == nil)
	}
}
