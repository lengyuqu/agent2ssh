import Foundation

/// The four host attributes the sidebar can filter on and show in a row.
///
/// Kept in one place so the filter, catalog, display preference and row
/// rendering all name the same four fields in the same order.
enum HostAttribute: String, CaseIterable, Identifiable, Hashable, Sendable {
    case env, role, owner, tags

    var id: String { rawValue }

    var title: String {
        switch self {
        case .env: L("环境")
        case .role: L("角色")
        case .owner: L("负责人")
        case .tags: L("标签")
        }
    }
}

/// The sidebar's temporary attribute filter: env, role, owner and tags.
///
/// Semantics follow the Tauri host list's filters and keep them explicit:
///
/// - Each attribute is independent and the four are combined with AND: a host
///   must satisfy every attribute that has a selection.
/// - Inside one attribute, multiple selected values are OR. A value matches
///   case-insensitively as a substring of the host's value (trimmed), the same
///   way `matchesFilter` / `matchesTag` in `HostList.tsx` work.
/// - An empty selection for an attribute is no constraint at all, including
///   hosts whose attribute is missing.
/// - Missing, nil and whitespace-only values count as "未设置". When a
///   non-empty value is selected, an unset host does not match; the explicit
///   `未设置` choice turns that on. For tags, a host with at least one
///   non-empty tag is not unset, and any selected tag value matches any of its
///   tags (OR, like `matchesTag`).
///
/// This is an in-memory value: nothing here is persisted, which is what keeps
/// temporary filtering separate from the persisted display-field preference.
struct HostAttributeFilter: Equatable, Sendable {
    struct Selection: Equatable, Sendable {
        var values: Set<String> = []
        var includesUnset = false

        var isEmpty: Bool { values.isEmpty && !includesUnset }
        var count: Int { values.count + (includesUnset ? 1 : 0) }
    }

    private var selections: [HostAttribute: Selection] = [:]

    init() {}

    init(env: Selection = Selection(), role: Selection = Selection(),
         owner: Selection = Selection(), tags: Selection = Selection()) {
        selections = [.env: env, .role: role, .owner: owner, .tags: tags]
    }

    subscript(attribute: HostAttribute) -> Selection {
        get { selections[attribute] ?? Selection() }
        set { selections[attribute] = newValue }
    }

    var isEmpty: Bool { HostAttribute.allCases.allSatisfy { self[$0].isEmpty } }
    var isActive: Bool { !isEmpty }

    /// Number of attributes with at least one selected value, for the badge.
    var activeCount: Int {
        HostAttribute.allCases.filter { !self[$0].isEmpty }.count
    }

    /// Trim the value like the Tauri filters do; a blank value is never a
    /// selectable option and never constrains a host.
    static func cleaned(_ value: String?) -> String {
        (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalized(_ value: String?) -> String {
        cleaned(value).lowercased()
    }

    mutating func toggle(_ attribute: HostAttribute, value: String) {
        let cleaned = Self.cleaned(value)
        guard !cleaned.isEmpty else { return }
        var selection = self[attribute]
        if selection.values.contains(cleaned) {
            selection.values.remove(cleaned)
        } else {
            selection.values.insert(cleaned)
        }
        self[attribute] = selection
    }

    mutating func toggleUnset(_ attribute: HostAttribute) {
        var selection = self[attribute]
        selection.includesUnset.toggle()
        self[attribute] = selection
    }

    mutating func clear(_ attribute: HostAttribute) {
        self[attribute] = Selection()
    }

    mutating func clearAll() {
        selections.removeAll()
    }

    /// Removes one active token from the chip row.
    mutating func remove(_ token: Token) {
        var selection = self[token.attribute]
        if let value = token.value {
            selection.values.remove(value)
        } else {
            selection.includesUnset = false
        }
        self[token.attribute] = selection
    }

    /// Whether a host passes every attribute that has a selection.
    func matches(_ host: Host) -> Bool {
        HostAttribute.allCases.allSatisfy { attribute in
            matches(host, attribute: attribute)
        }
    }

    func matches(_ host: Host, attribute: HostAttribute) -> Bool {
        let selection = self[attribute]
        guard !selection.isEmpty else { return true }
        let needles = selection.values.map(Self.normalized).filter { !$0.isEmpty }

        switch attribute {
        case .tags:
            let tags = (host.tags ?? [])
                .map(Self.cleaned)
                .filter { !$0.isEmpty }
            if tags.isEmpty { return selection.includesUnset }
            return tags.contains { tag in
                let haystack = tag.lowercased()
                return needles.contains { haystack.contains($0) }
            }
        case .env, .role, .owner:
            let value = Self.cleaned(host.value(for: attribute))
            guard !value.isEmpty else {
                return selection.includesUnset
            }
            let haystack = value.lowercased()
            return needles.contains { haystack.contains($0) }
        }
    }

    /// A compact summary for one attribute's menu button; nil when unfiltered.
    func summary(for attribute: HostAttribute) -> String? {
        let selection = self[attribute]
        guard !selection.isEmpty else { return nil }
        var parts: [String] = []
        if selection.includesUnset { parts.append(L("未设置")) }
        parts.append(contentsOf: selection.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        return parts.joined(separator: L("、"))
    }

    /// One removable active choice, shown as a chip under the filter bar.
    struct Token: Identifiable, Equatable, Sendable {
        let attribute: HostAttribute
        /// nil stands for the explicit `未设置` choice.
        let value: String?

        var id: String { "\(attribute.rawValue)\u{1f}\(value ?? "\u{0}")" }

        var display: String { value ?? L("未设置") }

        var label: String { L("移除筛选：\(attribute.title) \(display)") }

        var accessibilityIdentifier: String {
            "host-filter-chip-\(attribute.rawValue)-\(value ?? "unset")"
        }
    }

    /// Active choices in a deterministic order: attributes in enum order,
    /// `未设置` first, then values sorted like the menu.
    var tokens: [Token] {
        var tokens: [Token] = []
        for attribute in HostAttribute.allCases {
            let selection = self[attribute]
            if selection.includesUnset { tokens.append(Token(attribute: attribute, value: nil)) }
            for value in selection.values.sorted(by: {
                $0.localizedStandardCompare($1) == .orderedAscending
            }) {
                tokens.append(Token(attribute: attribute, value: value))
            }
        }
        return tokens
    }
}

/// Values available to pick for each attribute, derived from the current host
/// list. Derived on every render so a refresh, rename or external edit cannot
/// leave stale options behind.
struct HostAttributeCatalog: Equatable, Sendable {
    struct Options: Equatable, Sendable {
        var values: [String] = []
        /// At least one host has no non-empty value for this attribute.
        var hasUnset = false
    }

    let env: Options
    let role: Options
    let owner: Options
    let tags: Options

    init(hosts: [Host]) {
        env = Self.options(for: .env, hosts: hosts)
        role = Self.options(for: .role, hosts: hosts)
        owner = Self.options(for: .owner, hosts: hosts)
        let tagOptions = Self.tagOptions(hosts: hosts)
        tags = tagOptions
    }

    func options(for attribute: HostAttribute) -> Options {
        switch attribute {
        case .env: env
        case .role: role
        case .owner: owner
        case .tags: tags
        }
    }

    private static func options(for attribute: HostAttribute,
                                hosts: [Host]) -> Options {
        var displayByKey: [String: String] = [:]
        var hasUnset = false
        for host in hosts {
            let value = HostAttributeFilter.cleaned(host.value(for: attribute))
            guard !value.isEmpty else {
                hasUnset = true
                continue
            }
            let key = value.lowercased()
            if displayByKey[key] == nil { displayByKey[key] = value }
        }
        let values = displayByKey.values.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        return Options(values: values, hasUnset: hasUnset)
    }

    private static func tagOptions(hosts: [Host]) -> Options {
        var displayByKey: [String: String] = [:]
        var hasUnset = false
        for host in hosts {
            var nonEmpty = 0
            for raw in host.tags ?? [] {
                let value = HostAttributeFilter.cleaned(raw)
                guard !value.isEmpty else { continue }
                nonEmpty += 1
                let key = value.lowercased()
                if displayByKey[key] == nil { displayByKey[key] = value }
            }
            if nonEmpty == 0 { hasUnset = true }
        }
        let values = displayByKey.values.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        return Options(values: values, hasUnset: hasUnset)
    }
}

/// Which optional host attributes are drawn on each sidebar row.
///
/// This is a display preference, persisted in its own `UserDefaults` key. It
/// is deliberately separate from `HostAttributeFilter`, which is temporary and
/// never written anywhere.
struct HostDisplayPreferences: Equatable, Codable, Sendable {
    var env = false
    var role = false
    var owner = false
    var tags = false

    static let none = HostDisplayPreferences()
    static let all = HostDisplayPreferences(env: true, role: true, owner: true, tags: true)

    static let defaultsKey = "hostDisplayFields"

    init(env: Bool = false, role: Bool = false, owner: Bool = false, tags: Bool = false) {
        self.env = env
        self.role = role
        self.owner = owner
        self.tags = tags
    }

    private enum CodingKeys: String, CodingKey {
        case env, role, owner, tags
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        env = try values.decodeIfPresent(Bool.self, forKey: .env) ?? false
        role = try values.decodeIfPresent(Bool.self, forKey: .role) ?? false
        owner = try values.decodeIfPresent(Bool.self, forKey: .owner) ?? false
        tags = try values.decodeIfPresent(Bool.self, forKey: .tags) ?? false
    }

    func shows(_ attribute: HostAttribute) -> Bool {
        switch attribute {
        case .env: env
        case .role: role
        case .owner: owner
        case .tags: tags
        }
    }

    mutating func set(_ attribute: HostAttribute, _ shown: Bool) {
        switch attribute {
        case .env: env = shown
        case .role: role = shown
        case .owner: owner = shown
        case .tags: tags = shown
        }
    }

    mutating func toggle(_ attribute: HostAttribute) {
        set(attribute, !shows(attribute))
    }

    var isEmpty: Bool { !env && !role && !owner && !tags }
    var isActive: Bool { !isEmpty }

    var activeAttributes: [HostAttribute] {
        HostAttribute.allCases.filter(shows)
    }

    /// Loads the persisted preference; a missing or malformed document falls
    /// back to showing no optional fields rather than failing the sidebar.
    static func load(from defaults: UserDefaults = .standard) -> HostDisplayPreferences {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(HostDisplayPreferences.self, from: data)
        else { return .none }
        return decoded
    }

    /// Writes the preference to its own key; returns false if the write could
    /// not be read back, so the caller can keep the in-memory choice.
    @discardableResult
    func save(to defaults: UserDefaults = .standard) -> Bool {
        guard let data = try? JSONEncoder().encode(self) else { return false }
        defaults.set(data, forKey: Self.defaultsKey)
        return defaults.data(forKey: Self.defaultsKey) == data
    }

    /// The non-empty values a row would show, in attribute order.
    /// Missing or whitespace-only attributes are omitted, like the Tauri
    /// details column which renders nothing for an empty field.
    func displayRows(for host: Host) -> [HostAttributeDisplayRow] {
        var rows: [HostAttributeDisplayRow] = []
        for attribute in HostAttribute.allCases where shows(attribute) {
            guard let value = Self.displayValue(host, attribute: attribute) else { continue }
            rows.append(HostAttributeDisplayRow(attribute: attribute, value: value))
        }
        return rows
    }

    static func displayValue(_ host: Host, attribute: HostAttribute) -> String? {
        switch attribute {
        case .env, .role, .owner:
            let value = HostAttributeFilter.cleaned(host.value(for: attribute))
            return value.isEmpty ? nil : value
        case .tags:
            let tags = (host.tags ?? [])
                .map(HostAttributeFilter.cleaned)
                .filter { !$0.isEmpty }
            return tags.isEmpty ? nil : tags.joined(separator: L("、"))
        }
    }
}

struct HostAttributeDisplayRow: Equatable, Identifiable, Sendable {
    let attribute: HostAttribute
    let value: String

    var id: String { attribute.rawValue }
    var label: String { attribute.title }
    var accessibleText: String { L("\(attribute.title)：\(value)") }
}

/// What the sidebar shows when there are no sections to render.
///
/// The four failure/empty situations stay distinct: a failed read must not
/// look like an empty configuration, and a filter that matches nothing must
/// not look like "no hosts yet" to a user who has hosts configured.
enum HostSidebarEmptyState: Equatable, Sendable {
    case waitingService(String)
    case loading
    case readFailed(String)
    case noMatch(total: Int)
    case firstUse
    case noHosts

    static func resolve(available: Bool, status: String, hostsLoaded: Bool,
                        hostsReadError: String?, totalHosts: Int,
                        matchCount: Int, isFirstUse: Bool) -> HostSidebarEmptyState? {
        if matchCount > 0 { return nil }
        if !available { return .waitingService(status) }
        if let error = hostsReadError, !error.isEmpty { return .readFailed(error) }
        if !hostsLoaded { return .loading }
        if totalHosts > 0 { return .noMatch(total: totalHosts) }
        return isFirstUse ? .firstUse : .noHosts
    }
}

private extension Host {
    func value(for attribute: HostAttribute) -> String? {
        switch attribute {
        case .env: env
        case .role: role
        case .owner: owner
        case .tags: nil
        }
    }
}
