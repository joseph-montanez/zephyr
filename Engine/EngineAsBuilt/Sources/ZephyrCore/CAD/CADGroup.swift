// Sources/ZephyrCore/CAD/CADGroup.swift
import Foundation

/// Named selection groups (GROUP/UNGROUP/PICKSTYLE), Phase 2.2f.
///
/// A group is document model data: creation and removal push undo, the
/// table rides `CADDocumentSnapshot` (undo/redo), DXF (via `ZEPHYR_GROUP`
/// appID extendedData on member entities, rebuilt on import), and EAB (own
/// section). Anonymous groups take LT-style `*A<n>` names.
///
/// Pick behavior lives in `CADDocument.selectionExpansion(for:)` + the
/// `CADSelectionManager.groupExpansionProvider` hook: with PICKSTYLE bit 0
/// set, adding one member selects every member of each selectable group
/// containing it.
public struct CADGroup: Hashable, Sendable, Codable {
    /// DXF appID carrying membership (one 1000 payload = group name).
    public static let dxfAppID = "ZEPHYR_GROUP"
    /// Import-staging xdata key prefix (`group.member.<name>`).
    public static let stagingPrefix = "group.member."

    public var name: String
    public var members: [UUID]
    /// LT per-group selectable flag (DXF group code 70 bit 0). Members of
    /// an unselectable group pick individually under PICKSTYLE.
    public var isSelectable: Bool

    public init(name: String, members: [UUID], isSelectable: Bool = true) {
        self.name = name
        self.members = members
        self.isSelectable = isSelectable
    }
}

extension CADDocument {

    /// Groups selectable under the current PICKSTYLE containing a handle.
    public func selectableGroups(containing handle: UUID) -> [CADGroup] {
        guard pickStyle & 1 != 0 else { return [] }
        return groups.values.filter { group in
            group.isSelectable && group.members.contains(handle)
        }
    }

    /// Groups an UNGROUP pick resolves to for a handle: the selectable
    /// groups containing it (`selectableGroups(containing:)`), ordered
    /// for AutoCAD's Accept/Next prompt — highest level first. In the
    /// flat member model, level is containment: a candidate's depth is
    /// how many other candidates strictly contain its member set, so
    /// outermost groups (depth 0) come first, then larger groups, then
    /// name for a deterministic tie-break.
    public func ungroupCandidates(containing handle: UUID) -> [CADGroup] {
        let candidates = selectableGroups(containing: handle)
        guard candidates.count > 1 else { return candidates }
        let memberSets = candidates.map { Set($0.members) }
        func depth(of index: Int) -> Int {
            memberSets.indices.reduce(0) { count, other in
                count + (other != index
                    && memberSets[index].isStrictSubset(of: memberSets[other]) ? 1 : 0)
            }
        }
        return candidates.enumerated()
            .sorted { lhs, rhs in
                let lhsDepth = depth(of: lhs.offset)
                let rhsDepth = depth(of: rhs.offset)
                if lhsDepth != rhsDepth { return lhsDepth < rhsDepth }
                if lhs.element.members.count != rhs.element.members.count {
                    return lhs.element.members.count > rhs.element.members.count
                }
                return lhs.element.name < rhs.element.name
            }
            .map(\.element)
    }

    /// Handles one add-to-selection expands to under PICKSTYLE: the union
    /// of every selectable group containing the handle, restricted to
    /// members that still exist. Without the PICKSTYLE group bit, or when
    /// no selectable group contains the handle, the handle alone.
    public func selectionExpansion(for handle: UUID) -> Set<UUID> {
        let containing = selectableGroups(containing: handle)
        guard !containing.isEmpty else { return [handle] }
        var expanded: Set<UUID> = [handle]
        for group in containing {
            for member in group.members where entity(for: member) != nil {
                expanded.insert(member)
            }
        }
        return expanded
    }

    /// Next LT-style anonymous group name (`*A<n>` over the max in use).
    public func nextAnonymousGroupName() -> String {
        var maxNumber = 0
        for name in groups.keys where name.hasPrefix("*A") {
            if let number = Int(name.dropFirst(2)) {
                maxNumber = max(maxNumber, number)
            }
        }
        return "*A\(maxNumber + 1)"
    }

    /// Creates a named group over existing entities. Members that name no
    /// entity are dropped; needs at least one live member. Pushes undo.
    @discardableResult
    public func createGroup(named name: String, members: [UUID]) -> CADGroup? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let live = members.filter { entity(for: $0) != nil }
        guard !live.isEmpty else { return nil }
        pushUndo()
        var seen = Set<UUID>()
        let group = CADGroup(
            name: trimmed, members: live.filter { seen.insert($0).inserted })
        groups[trimmed] = group
        markEdited(regenerate: true)
        return group
    }

    /// Removes the named group (members stay). Pushes undo. False when
    /// no group of that name exists (case-insensitive).
    @discardableResult
    public func ungroup(named name: String) -> Bool {
        ungroupGroups(named: [name]) == 1
    }

    /// Removes every named group that exists (members stay), as ONE
    /// undo entry. Names match case-insensitively; unknown names and
    /// duplicates are ignored. Returns how many groups were removed;
    /// zero removals push no undo.
    @discardableResult
    public func ungroupGroups(named names: [String]) -> Int {
        var keys: [String] = []
        for name in names {
            guard let key = groups.keys.first(where: {
                $0.caseInsensitiveCompare(name) == .orderedSame
            }), !keys.contains(key) else { continue }
            keys.append(key)
        }
        guard !keys.isEmpty else { return 0 }
        pushUndo()
        for key in keys {
            groups.removeValue(forKey: key)
        }
        markEdited(regenerate: true)
        return keys.count
    }

    /// Removes every group in the document (members stay) as ONE undo
    /// entry. Returns how many groups were removed.
    @discardableResult
    public func ungroupAllGroups() -> Int {
        ungroupGroups(named: Array(groups.keys))
    }
}
