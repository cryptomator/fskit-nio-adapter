/// The items a volume handed to FSKit: the current instance of each node with the lookups of the node, which of them FSKit holds open, and what FSKit's cache of each file and directory holds.
///
/// It takes the steps that decide what FSKit is handed and what an open may do:
/// - A reply that hands out an item counts a lookup of its node and starts tracking the item only if FSKit's result could be built from it, since FSKit never receives an item whose result initializer refused the values it was given.
/// - An open or upgrade of a node's current item is decided by `CacheValidity`, given whether FSKit holds the item open, which a grant notes and a close or a reclaim clears. One of an item that a new one has replaced is answered with a revoke.
/// - A reclaim removes the item. If FSKit refuses it while a revoke of the item runs or after one succeeded, the next lookup of the node hands out a new item instead.
///
/// FSKit reclaims an item only if it and the kernel counted the same number of replies that handed the item out. The kernel can drop a reply that arrives while it tears down the vnode of a revoked item, and then looks the name up again. FSKit has counted that reply, so it never reclaims the item, and only a new item gets the node out of that state. If the kernel did count the reply, it may keep using the item without another lookup. Then the next open that finds the item revoked and not held open revokes it again.
///
/// A value without a lock of its own: the volume keeps it under the lock in which it replies with items, grants caches and reclaims items.
public struct HandedOutItems<Item: AnyObject> {
	private var table: ItemTable<Item>
	/// The item FSKit holds open, by node id.
	private var open: [UInt64: Item] = [:]
	public var validity = CacheValidity<Item>()

	/// - Parameter make: Makes the item for a node id that has none, or whose item is to be replaced.
	public init(make: @escaping (UInt64) -> Item) {
		self.table = ItemTable(make: make)
	}

	/// Hands out the item of a reply's record. Builds FSKit's result from the item and its newest record, and only if `build` made one, counts a lookup of the node and gives `CacheValidity` both records.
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

	/// Hands out an item without a record, which `CacheValidity` does not track, as the activation does for the root when its record could not be read. Counts a lookup of the node only if `build` made a result.
	///
	/// - Parameter build: Returns `nil` when a result initializer refuses the values it was given.
	public mutating func handOut<Result>(_ nodeId: UInt64, _ build: (Item) -> Result?) -> Result? {
		table.handOut(nodeId, build)
	}

	/// Decides an open or upgrade before anything is sent for it, and does not note the item open. The node's current item is decided by `CacheValidity.admit`, given whether FSKit holds it open, and a revoke it answers with is claimed. An item that a new one has replaced is always answered with a revoke, which is not claimed, since `CacheValidity` no longer tracks the item. The caller has to run the revoke either way.
	public mutating func admit(_ item: Item, nodeId: UInt64) -> CacheValidity<Item>.Admission {
		guard table.isCurrent(item, nodeId: nodeId) else {
			return .revoke
		}
		return validity.admit(item, nodeId: nodeId, heldOpen: isOpen(item, nodeId: nodeId))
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

	/// Reclaims an item if FSKit lets it go: removes it, stops tracking it and notes that FSKit no longer holds it open, unless a new one has replaced it. If FSKit refuses while a revoke of the item runs or after one succeeded, the next lookup of its node hands out a new one. Any other refused item stays, since the kernel may use it and hold it open after the lookup that raced the reclaim.
	///
	/// - Parameter letGo: What `FSItem.tryReclaim` returned.
	/// - Returns: The number of lookups of the node to forget, or `nil` if FSKit refused or a new item has replaced this one.
	public mutating func reclaim(_ item: Item, nodeId: UInt64, letGo: Bool) -> UInt64? {
		guard letGo else {
			if validity.hasClaimedRevoke(item, nodeId: nodeId) {
				table.retire(nodeId)
			}
			return nil
		}
		guard let lookups = table.removeIfCurrent(item, nodeId: nodeId) else {
			return nil
		}
		closed(item, nodeId: nodeId)
		validity.reclaimed(nodeId)
		return lookups
	}
}
