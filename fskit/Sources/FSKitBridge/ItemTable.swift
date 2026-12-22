/// Maps node ids to items, so that repeated lookups of one node return the same instance until it is retired, as FSKit's reclaim accounting requires. It counts the lookups of each node, which a `FORGET` hands back to the server.
///
/// A value without a lock of its own: `HandedOutItems` holds it, which the volume keeps under its state lock.
struct ItemTable<Item: AnyObject> {
	private struct Entry {
		let item: Item
		let lookups: UInt64
		/// Whether the next lookup replaces the item.
		var retired = false
	}

	private let make: (UInt64) -> Item
	private var entries: [UInt64: Entry] = [:]

	/// - Parameter make: Makes the item for a node id that has none, or whose item is retired.
	init(make: @escaping (UInt64) -> Item) {
		self.make = make
	}

	/// Returns what `build` makes of the current instance for a node id, or of a new one if there is none or it is retired, and counts a lookup of the node only if `build` made something. A result that could not be built never reaches FSKit, so its lookup is not among those a reclaim hands back. A new instance takes over the lookups of the retired one it replaces.
	///
	/// - Parameter build: Returns `nil` when a result initializer refuses the values it was given.
	mutating func handOut<Result>(_ nodeId: UInt64, _ build: (Item) -> Result?) -> Result? {
		let entry = entries[nodeId]
		let item = entry.flatMap { $0.retired ? nil : $0.item } ?? make(nodeId)
		guard let result = build(item) else {
			return nil
		}
		entries[nodeId] = Entry(item: item, lookups: (entry?.lookups ?? 0) + 1)
		return result
	}

	/// Makes the next lookup of the node hand out a new instance in place of its item.
	mutating func retire(_ nodeId: UInt64) {
		entries[nodeId]?.retired = true
	}

	/// Whether the item is the one mapped to its node id. A retired item still is until a lookup replaces it.
	func isCurrent(_ item: Item, nodeId: UInt64) -> Bool {
		entries[nodeId]?.item === item
	}

	/// Removes an item, unless a later lookup has replaced it.
	///
	/// - Returns: The number of lookups of its node, or `nil` if it was not the one mapped to its node id.
	mutating func removeIfCurrent(_ item: Item, nodeId: UInt64) -> UInt64? {
		guard let entry = entries[nodeId], entry.item === item else {
			return nil
		}
		entries.removeValue(forKey: nodeId)
		return entry.lookups
	}
}
