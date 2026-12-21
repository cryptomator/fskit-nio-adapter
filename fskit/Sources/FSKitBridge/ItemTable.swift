/// Maps node ids to items, so that repeated lookups of one node return the same instance, as FSKit's reclaim accounting requires. It counts the lookups of each, which a `FORGET` hands back to the server.
///
/// A value without a lock of its own: `HandedOutItems` holds it, which the volume keeps under its state lock.
struct ItemTable<Item: AnyObject> {
	private let make: (UInt64) -> Item
	private var entries: [UInt64: (item: Item, lookups: UInt64)] = [:]

	/// - Parameter make: Makes the item for a node id that has none.
	init(make: @escaping (UInt64) -> Item) {
		self.make = make
	}

	/// Returns what `build` makes of the one instance for a node id, and counts a lookup of the instance only if `build` made something. A result that could not be built never reaches FSKit, so its lookup is not among those a reclaim hands back.
	///
	/// - Parameter build: Returns `nil` when a result initializer refuses the values it was given.
	mutating func handOut<Result>(_ nodeId: UInt64, _ build: (Item) -> Result?) -> Result? {
		let item = entries[nodeId]?.item ?? make(nodeId)
		guard let result = build(item) else {
			return nil
		}
		entries[nodeId] = (item, (entries[nodeId]?.lookups ?? 0) + 1)
		return result
	}

	/// Removes an item, unless a lookup after its reclaim has replaced it.
	///
	/// - Returns: The number of lookups of the removed item, or `nil` if it was not the one mapped to its node id.
	mutating func removeIfCurrent(_ item: Item, nodeId: UInt64) -> UInt64? {
		guard let entry = entries[nodeId], entry.item === item else {
			return nil
		}
		entries.removeValue(forKey: nodeId)
		return entry.lookups
	}
}
