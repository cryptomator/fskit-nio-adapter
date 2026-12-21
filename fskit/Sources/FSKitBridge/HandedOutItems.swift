/// The items a volume handed to FSKit: the one instance of each node with its lookups, which of them FSKit holds open, and what FSKit's cache of each file and directory holds.
///
/// It takes the steps that decide what FSKit is handed and what an open may do:
/// - A reply that hands out an item counts a lookup of it and starts tracking it only if FSKit's result could be built from it, since FSKit never receives an item whose result initializer refused the values it was given.
/// - An open or upgrade is decided by `CacheValidity`, given whether FSKit holds the item open, which a grant notes and a close or a reclaim clears.
///
/// A value without a lock of its own: the volume keeps it under the lock in which it replies with items, grants caches and reclaims items.
public struct HandedOutItems<Item: AnyObject> {
	private var table: ItemTable<Item>
	/// The item FSKit holds open, by node id.
	private var open: [UInt64: Item] = [:]
	public var validity = CacheValidity<Item>()

	/// - Parameter make: Makes the item for a node id that has none.
	public init(make: @escaping (UInt64) -> Item) {
		self.table = ItemTable(make: make)
	}

	/// Hands out the item of a reply's record. Builds FSKit's result from the item and its newest record, and only if `build` made one, counts a lookup of the item and gives `CacheValidity` both records.
	///
	/// - Parameters:
	///   - ledger: Takes the reply's record and returns the item's newest one.
	///   - build: Returns `nil` when a result initializer refuses the values it was given.
	public mutating func handOut<Result>(_ received: Attributes, ledger: inout AttributeLedger, _ build: (Item, Attributes) -> Result?) -> Result? {
		let newest = ledger.newest(received)
		guard let (item, result) = table.handOut(received.nodeId, { item in build(item, newest).map { (item, $0) } }) else {
			return nil
		}
		validity.handedOut(item, received, newest: newest)
		return result
	}

	/// Hands out an item without a record, which `CacheValidity` does not track, as the activation does for the root when its record could not be read. Counts a lookup of it only if `build` made a result.
	///
	/// - Parameter build: Returns `nil` when a result initializer refuses the values it was given.
	public mutating func handOut<Result>(_ nodeId: UInt64, _ build: (Item) -> Result?) -> Result? {
		table.handOut(nodeId, build)
	}

	/// Decides an open or upgrade before anything is sent for it, as `CacheValidity.admit` does, given whether FSKit holds the item open. Does not note the item open. A revoke it answers with is claimed, and the caller has to run it.
	public mutating func admit(_ item: Item, nodeId: UInt64) -> CacheValidity<Item>.Admission {
		validity.admit(item, nodeId: nodeId, heldOpen: isOpen(item, nodeId: nodeId))
	}

	/// Decides an open or upgrade as `admit` does, and notes that FSKit holds the item open if it is granted.
	public mutating func grant(_ item: Item, nodeId: UInt64) -> CacheValidity<Item>.Admission {
		let admission = admit(item, nodeId: nodeId)
		if admission == .grant {
			open[nodeId] = item
		}
		return admission
	}

	/// Notes that FSKit no longer holds the item open.
	public mutating func closed(_ item: Item, nodeId: UInt64) {
		if isOpen(item, nodeId: nodeId) {
			open.removeValue(forKey: nodeId)
		}
	}

	/// Whether a grant of the item was followed by neither its close nor its reclaim.
	public func isOpen(_ item: Item, nodeId: UInt64) -> Bool {
		open[nodeId] === item
	}

	/// Removes an item, stops tracking it and notes that FSKit no longer holds it open, unless a lookup after its reclaim has replaced it.
	///
	/// - Returns: The number of lookups of the removed item, or `nil` if it was not the one mapped to its node id.
	public mutating func removeIfCurrent(_ item: Item, nodeId: UInt64) -> UInt64? {
		guard let lookups = table.removeIfCurrent(item, nodeId: nodeId) else {
			return nil
		}
		closed(item, nodeId: nodeId)
		validity.reclaimed(nodeId)
		return lookups
	}
}
