import Foundation

struct HostSection: Identifiable {
    let id: String
    let title: String
    let hosts: [Host]
}

struct HostDirectory {
    let sections: [HostSection]
    var matches: [Host] { sections.flatMap(\.hosts) }

    init(hosts: [Host], groups: [HostGroup], query: String,
         attributeFilter: HostAttributeFilter = HostAttributeFilter(),
         sortOrder: HostSortOrder = .defaultOrder, retainedHosts: Set<String>? = nil,
         connectionRanks: [String: Int]? = nil) {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let buckets = Dictionary(grouping: hosts) { $0.group ?? "default" }
        let missing = buckets.keys.filter { key in !groups.contains { $0.id == key } }.sorted()
        // Keep the daemon's ordering, including its tie-breaks. A legacy daemon
        // may know hosts but have no group endpoint.
        sections = (groups.map(\.id) + missing).compactMap { id in
            let found = groups.first { $0.id == id }?.name
            let title = id == "default" && (found == nil || found == "Default") ? L("默认分组") : (found ?? id)
            let members = (buckets[id] ?? []).filter { host in
                attributeFilter.matches(host) && words.allSatisfy { word in
                    host.matches(word) || title.localizedStandardContains(word)
                }
            }
            guard !members.isEmpty else { return nil }
            let sorted = connectionRanks.map { sortOrder.sorted(members, connectionRanks: $0) }
                ?? sortOrder.sorted(members, retainedHosts: retainedHosts)
            return HostSection(id: id, title: title, hosts: sorted)
        }
    }

    func target(_ selection: String?) -> Host? {
        matches.first { $0.name == selection } ?? matches.first
    }

    func move(_ selection: String?, by offset: Int) -> String? {
        let items = matches
        guard let index = items.firstIndex(where: { $0.name == selection }) else { return items.first?.name }
        return items[min(max(0, index + offset), items.count - 1)].name
    }

    /// A Shift selection is limited to the current members of one section.
    static func range(from anchor: String, through host: String, in section: [Host]) -> [String]? {
        guard let from = section.firstIndex(where: { $0.name == anchor }),
              let to = section.firstIndex(where: { $0.name == host }) else { return nil }
        return section[min(from, to)...max(from, to)].map(\.name)
    }

    static func hasSearch(_ query: String) -> Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether any temporary narrowing is active. Used for expansion, zero-match
    /// wording and the "clear filter" action, so search and attribute filters
    /// always travel as one condition over the same result set.
    static func isFiltering(query: String, attributeFilter: HostAttributeFilter) -> Bool {
        hasSearch(query) || attributeFilter.isActive
    }

    /// A folded group opens temporarily while a search or attribute filter is
    /// active and returns to the user's folded state when it is cleared. The
    /// folded preference itself is never written here.
    static func isSectionExpanded(sectionId: String, query: String,
                                  attributeFilter: HostAttributeFilter = HostAttributeFilter(),
                                  foldedGroups: Set<String>) -> Bool {
        isFiltering(query: query, attributeFilter: attributeFilter)
            || !foldedGroups.contains(sectionId)
    }
}
