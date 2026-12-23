import Foundation

struct HostSection: Identifiable {
    let id: String
    let title: String
    let hosts: [Host]
}

struct HostDirectory {
    let sections: [HostSection]
    var matches: [Host] { sections.flatMap(\.hosts) }

    init(hosts: [Host], groups: [HostGroup], query: String) {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let buckets = Dictionary(grouping: hosts) { $0.group ?? "default" }
        let missing = buckets.keys.filter { key in !groups.contains { $0.id == key } }.sorted()
        // Keep the daemon's ordering, including its tie-breaks. A legacy daemon
        // may know hosts but have no group endpoint.
        sections = (groups.map(\.id) + missing).compactMap { id in
            let found = groups.first { $0.id == id }?.name
            let title = id == "default" && (found == nil || found == "Default") ? L("默认分组") : (found ?? id)
            let members = (buckets[id] ?? []).filter { host in
                words.allSatisfy { word in
                    host.matches(word) || title.localizedStandardContains(word)
                }
            }
            guard !members.isEmpty else { return nil }
            return HostSection(id: id, title: title, hosts: members)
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

    static func isSectionExpanded(sectionId: String, query: String, foldedGroups: Set<String>) -> Bool {
        !query.isEmpty || !foldedGroups.contains(sectionId)
    }
}
