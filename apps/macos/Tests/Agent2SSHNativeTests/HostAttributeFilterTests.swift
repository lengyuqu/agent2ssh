import Foundation
import Testing
@testable import Agent2SSHNative

/// M12 主机属性筛选与显示字段.
///
/// The filter's semantics are deliberately pinned here, independent of SwiftUI:
/// one attribute's values are OR (each a trimmed, case-insensitive substring,
/// like Tauri's `matchesFilter` / `matchesTag`), different attributes are AND,
/// an empty attribute selection is no constraint, and missing/whitespace-only
/// values count as "未设置" only when that choice is explicitly selected.
@Suite("M12 Host Attribute Filter")
struct HostAttributeFilterTests {

    // MARK: Fixture with duplicate values, empty attributes, Chinese and multi-tags

    private func host(_ name: String, group: String = "prod", env: String? = nil,
                      role: String? = nil, owner: String? = nil,
                      tags: [String]? = nil) -> Agent2SSHNative.Host {
        Agent2SSHNative.Host(name: name, host: "127.0.0.1", user: "tester", port: 22,
                             tags: tags, group: group, env: env, role: role, owner: owner)
    }

    private var sampleHosts: [Agent2SSHNative.Host] {
        [
            host("prod-db-01", group: "prod", env: "生产", role: "数据库", owner: "张三",
                 tags: ["主库", "核心"]),
            host("prod-db-02", group: "prod", env: "生产", role: "数据库", owner: "张三",
                 tags: ["只读"]),
            host("prod-web-01", group: "prod", env: "生产", role: "Web", owner: "李四",
                 tags: ["核心", "对外"]),
            host("staging-db", group: "staging", env: "预发", role: "数据库", owner: "张三",
                 tags: []),
            host("dev-box", group: "dev", env: nil, role: "开发", owner: nil,
                 tags: ["测试", "核心"]),
            host("lab-blank", group: "edge", env: "  ", role: "", owner: "   ",
                 tags: [" "]),
            host("prod-case", group: "prod", env: "Prod", role: " 数据库 ", owner: "王五",
                 tags: ["核心", "只读"]),
        ]
    }

    private var sampleGroups: [HostGroup] {
        [
            HostGroup(id: "prod", name: "生产组", color: "#337755", sortOrder: 0),
            HostGroup(id: "staging", name: "预发组", color: "#335577", sortOrder: 1),
            HostGroup(id: "dev", name: "开发组", color: "#775533", sortOrder: 2),
            HostGroup(id: "edge", name: "边缘组", color: "#555555", sortOrder: 3),
        ]
    }

    private func names(_ directory: HostDirectory) -> [String] {
        directory.matches.map(\.name)
    }

    // MARK: Catalog

    @Test("Catalog dedupes values across groups, keeps multi-tags and marks empty attributes")
    func catalogDeduplicatesAndMarksUnset() {
        let catalog = HostAttributeCatalog(hosts: sampleHosts)
        // 生产 and Prod are distinct values case-insensitively? They differ by
        // text, so both appear; duplicate "数据库" in two hosts appears once.
        #expect(catalog.env.values.contains("生产"))
        #expect(catalog.env.values.contains("预发"))
        #expect(catalog.env.values.contains("Prod"))
        #expect(catalog.env.hasUnset, "nil 与空白环境都必须产生未设置选项")
        #expect(catalog.role.values.filter { $0 == "数据库" }.count == 1)
        #expect(catalog.role.hasUnset, "空字符串角色算未设置")
        let owners = ["李四", "王五", "张三"].sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        #expect(catalog.owner.values == owners)
        #expect(catalog.owner.hasUnset)
        #expect(Set(catalog.tags.values) == Set(["主库", "核心", "只读", "对外", "测试"]))
        #expect(catalog.tags.hasUnset, "空数组和纯空白标签都算无标签")
    }

    @Test("Catalog dedupes case-insensitively but preserves one display spelling")
    func catalogCaseInsensitiveDedupe() {
        let hosts = [
            host("a", env: "Prod"),
            host("b", env: "prod"),
            host("c", env: " prod "),
        ]
        let catalog = HostAttributeCatalog(hosts: hosts)
        #expect(catalog.env.values.count == 1)
        #expect(catalog.env.hasUnset == false)
    }

    // MARK: Matching semantics

    @Test("Empty filter leaves every host, including hosts with missing attributes")
    func emptyFilterMatchesEverything() {
        let filter = HostAttributeFilter()
        #expect(!filter.isActive)
        #expect(sampleHosts.allSatisfy(filter.matches))
    }

    @Test("Attribute values match as trimmed case-insensitive substrings")
    func substringSemantics() {
        var filter = HostAttributeFilter()
        filter.toggle(.role, value: "数据")
        #expect(filter.matches(sampleHosts[0]), "选中「数据」应命中「数据库」，同 Tauri includes")
        #expect(!filter.matches(sampleHosts[2]))
        // Leading/trailing spaces in a typed value are trimmed.
        filter = HostAttributeFilter()
        filter.toggle(.env, value: "  PROD  ")
        #expect(filter.matches(sampleHosts[6]), "大小写与首尾空白不应影响匹配")
        // A blank value is never stored as a constraint.
        filter.toggle(.env, value: "   ")
        #expect(filter.toggleCount(for: .env) == 1)
    }

    @Test("Multi-select inside one attribute is OR, across attributes is AND")
    func multiSelectOrAcrossAttributesAnd() {
        var filter = HostAttributeFilter()
        filter.toggle(.env, value: "生产")
        filter.toggle(.env, value: "预发")
        filter.toggle(.role, value: "数据库")
        let result = sampleHosts.filter(filter.matches).map(\.name)
        #expect(result == ["prod-db-01", "prod-db-02", "staging-db"])

        filter.toggle(.owner, value: "张三")
        #expect(sampleHosts.filter(filter.matches).map(\.name)
                == ["prod-db-01", "prod-db-02", "staging-db"],
                "负责人是同一组选择，不应收窄")

        filter.clear(.owner)
        filter.toggle(.owner, value: "李四")
        #expect(sampleHosts.filter(filter.matches).isEmpty,
                "不同属性之间必须同时满足，李四没有数据库角色")
    }

    @Test("Unset must be chosen explicitly and empty values never match a value filter")
    func unsetRules() {
        var filter = HostAttributeFilter()
        filter.toggle(.env, value: "生产")
        #expect(!filter.matches(sampleHosts[4]), "未设置环境的主机不应命中具体环境值")
        #expect(!filter.matches(sampleHosts[5]), "空白环境也算未设置")
        #expect(!filter.matches(sampleHosts[3]))

        filter.toggleUnset(.env)
        #expect(filter.matches(sampleHosts[4]))
        #expect(filter.matches(sampleHosts[5]))
        #expect(filter.matches(sampleHosts[0]), "未设置与具体值是 OR")
        #expect(!filter.matches(sampleHosts[3]), "已设置预发仍不匹配")

        filter = HostAttributeFilter()
        filter.toggleUnset(.env)
        let onlyUnset = sampleHosts.filter(filter.matches).map(\.name)
        #expect(onlyUnset == ["dev-box", "lab-blank"])
    }

    @Test("Tags match any tag with OR and unset excludes hosts that have tags")
    func tagMatching() {
        var filter = HostAttributeFilter()
        filter.toggle(.tags, value: "核心")
        #expect(sampleHosts.filter(filter.matches).map(\.name)
                == ["prod-db-01", "prod-web-01", "dev-box", "prod-case"])
        filter.toggle(.tags, value: "只读")
        #expect(sampleHosts.filter(filter.matches).map(\.name)
                == ["prod-db-01", "prod-db-02", "prod-web-01", "dev-box", "prod-case"],
                "多个标签选择是 OR，跨多标签主机应命中")

        filter = HostAttributeFilter()
        filter.toggleUnset(.tags)
        #expect(sampleHosts.filter(filter.matches).map(\.name) == ["staging-db", "lab-blank"],
                "空数组与纯空白标签都是无标签")

        filter.toggle(.tags, value: "核心")
        #expect(filter.matches(sampleHosts[0]), "有标签的主机可命中具体值")
        #expect(filter.matches(sampleHosts[3]), "无标签主机由未设置选项命中")
    }

    @Test("Clearing one attribute or all restores the unfiltered set")
    func clearing() {
        var filter = HostAttributeFilter()
        filter.toggle(.env, value: "生产")
        filter.toggle(.role, value: "数据库")
        filter.toggleUnset(.owner)
        #expect(filter.activeCount == 3)
        filter.clear(.role)
        #expect(filter.activeCount == 2)
        #expect(filter[.role].isEmpty)
        filter.clear(.owner)
        #expect(filter.matches(sampleHosts[2]), "清除角色和负责人后仅剩环境条件")
        filter.clearAll()
        #expect(filter.isEmpty)
        #expect(sampleHosts.allSatisfy(filter.matches))
    }

    @Test("Removing a token clears only that value or unset choice")
    func tokenRemoval() {
        var filter = HostAttributeFilter()
        filter.toggle(.env, value: "生产")
        filter.toggle(.env, value: "预发")
        filter.toggleUnset(.env)
        let tokens = filter.tokens
        #expect(tokens.map(\.display) == ["未设置", "生产", "预发"])
        filter.remove(tokens[0])
        #expect(!filter[.env].includesUnset)
        #expect(filter[.env].values == ["预发", "生产"])
        filter.remove(filter.tokens[0])
        #expect(filter[.env].values == ["预发"])
        filter.remove(filter.tokens[0])
        #expect(filter.isEmpty)
    }

    // MARK: Directory composition

    @Test("Groups, multi-word search and attribute filters narrow one result set")
    func directoryCombinesAllCriteria() {
        var filter = HostAttributeFilter()
        filter.toggle(.env, value: "生产")
        filter.toggle(.tags, value: "核心")

        let directory = HostDirectory(hosts: sampleHosts, groups: sampleGroups,
                                      query: "数据库 张三", attributeFilter: filter)
        // 生产 + 核心 + 搜索词（数据库/张三）→ prod-db-01 only.
        #expect(names(directory) == ["prod-db-01"])
        #expect(directory.sections.map(\.id) == ["prod"])
        #expect(directory.sections.first?.title == "生产组")

        let byText = HostDirectory(hosts: sampleHosts, groups: sampleGroups,
                                   query: "生产组 核心", attributeFilter: HostAttributeFilter())
        #expect(names(byText) == ["prod-db-01", "prod-web-01", "prod-case"],
                "分组标题也参与多词搜索，且属性筛选无权时只由搜索决定")

        let combined = HostDirectory(hosts: sampleHosts, groups: sampleGroups,
                                     query: "生产组 核心", attributeFilter: filter)
        #expect(names(combined) == ["prod-db-01", "prod-web-01"],
                "搜索与属性条件必须作用于同一份结果")
    }

    @Test("Zero match keeps sections empty; folded groups expand on any filter and restore after clearing")
    func foldedGroupsExpandWithAttributeFilter() {
        let folded: Set<String> = ["prod", "staging"]
        var filter = HostAttributeFilter()
        #expect(!HostDirectory.isSectionExpanded(sectionId: "prod", query: "",
                                                 attributeFilter: filter,
                                                 foldedGroups: folded))
        filter.toggle(.env, value: "预发")
        #expect(HostDirectory.isSectionExpanded(sectionId: "prod", query: "",
                                                attributeFilter: filter,
                                                foldedGroups: folded),
                "属性筛选生效时折叠组临时展开")
        let directory = HostDirectory(hosts: sampleHosts, groups: sampleGroups,
                                      query: "", attributeFilter: filter)
        #expect(names(directory) == ["staging-db"])
        #expect(directory.sections.map(\.id) == ["staging"])

        filter.clearAll()
        #expect(!HostDirectory.isSectionExpanded(sectionId: "prod", query: "",
                                                 attributeFilter: filter,
                                                 foldedGroups: folded),
                "清除后恢复用户折叠状态")
        #expect(folded == ["prod", "staging"])

        filter.toggle(.env, value: "不存在")
        let zero = HostDirectory(hosts: sampleHosts, groups: sampleGroups,
                                 query: "", attributeFilter: filter)
        #expect(zero.sections.isEmpty && zero.matches.isEmpty)
        #expect(HostDirectory.isFiltering(query: "", attributeFilter: filter))
        #expect(!HostDirectory.isFiltering(query: "   ", attributeFilter: HostAttributeFilter()))
    }

    @Test("Keyboard target and movement follow the filtered result set")
    func keyboardNavigationUsesFilteredResults() {
        var filter = HostAttributeFilter()
        filter.toggle(.env, value: "生产")
        let directory = HostDirectory(hosts: sampleHosts, groups: sampleGroups,
                                      query: "", attributeFilter: filter)
        #expect(names(directory) == ["prod-db-01", "prod-db-02", "prod-web-01"])
        #expect(directory.target("staging-db")?.name == "prod-db-01",
                "隐藏的选中主机不应成为回车目标")
        #expect(directory.move("prod-db-01", by: 1) == "prod-db-02")
        #expect(directory.move("prod-web-01", by: 1) == "prod-web-01")
        #expect(directory.move("dev-box", by: 1) == "prod-db-01",
                "不在结果中的旧选择应回落到第一个命中")
    }

    @Test("Reordering the host list keeps matches and alias-keyed selection stable")
    func reorderKeepsIdentity() {
        var filter = HostAttributeFilter()
        filter.toggle(.role, value: "数据库")
        let forward = HostDirectory(hosts: sampleHosts, groups: sampleGroups,
                                    query: "", attributeFilter: filter)
        let reversed = HostDirectory(hosts: sampleHosts.reversed(), groups: sampleGroups,
                                     query: "", attributeFilter: filter)
        #expect(Set(names(forward)) == Set(["prod-db-01", "prod-db-02", "staging-db", "prod-case"]))
        #expect(Set(names(reversed)) == Set(names(forward)),
                "重排不应改变命中集合，选择按别名保留而不是位置")
        // Hidden-selected reporting still works against the same alias identity.
        let visible = Set(names(forward))
        let selected: Set<String> = ["prod-db-01", "dev-box"]
        let plan = HostBatchPlanner.plan(selected: selected, hosts: sampleHosts,
                                         visible: visible, retained: [], connecting: [],
                                         canWrite: true)
        #expect(plan.targets.map(\.host.name) == ["dev-box", "prod-db-01"],
                "两个已选主机仍在删除范围内，隐藏项不被静默丢弃")
        #expect(plan.hidden == ["dev-box"])
    }

    @Test("A renamed host is re-evaluated by the same temporary filter")
    func renameKeepsFilterApplied() {
        var filter = HostAttributeFilter()
        filter.toggle(.env, value: "生产")
        var hosts = sampleHosts
        let before = HostDirectory(hosts: hosts, groups: sampleGroups, query: "",
                                   attributeFilter: filter)
        #expect(names(before).contains("prod-db-01"))

        // External rename preserves attributes: same hit, new stable alias.
        let index = hosts.firstIndex { $0.name == "prod-db-01" }!
        hosts[index].name = "prod-db-01-renamed"
        let after = HostDirectory(hosts: hosts, groups: sampleGroups, query: "",
                                  attributeFilter: filter)
        #expect(names(after).contains("prod-db-01-renamed"))
        #expect(!names(after).contains("prod-db-01"))

        // Rename that moves env out of the filter drops out of the matches.
        hosts[index].env = "预发"
        let moved = HostDirectory(hosts: hosts, groups: sampleGroups, query: "",
                                  attributeFilter: filter)
        #expect(!names(moved).contains("prod-db-01-renamed"))
        #expect(names(moved) == ["prod-db-02", "prod-web-01"])
    }

    // MARK: Display fields preference

    @Test("Display fields start empty, toggle independently and render only present values")
    func displayRows() {
        var prefs = HostDisplayPreferences()
        #expect(prefs.isEmpty)
        #expect(prefs.displayRows(for: sampleHosts[0]).isEmpty,
                "未开启字段时不展示任何属性")

        prefs.toggle(.env)
        prefs.set(.tags, true)
        var rows = prefs.displayRows(for: sampleHosts[0])
        #expect(rows.map(\.attribute) == [.env, .tags])
        #expect(rows.map(\.value) == ["生产", "主库、核心"])
        #expect(rows[0].accessibleText == "环境：生产")

        // Absent/blank attributes are omitted rather than rendered as placeholders.
        #expect(prefs.displayRows(for: sampleHosts[5]).isEmpty)

        prefs = .all
        rows = prefs.displayRows(for: sampleHosts[0])
        #expect(rows.map(\.attribute) == [.env, .role, .owner, .tags])
        #expect(prefs.activeAttributes == [.env, .role, .owner, .tags])
        prefs.toggle(.owner)
        #expect(!prefs.shows(.owner))
        #expect(prefs.activeAttributes == [.env, .role, .tags])
    }

    @Test("Long values stay complete in the model; the view is the only truncation point")
    func longValuePreserved() {
        let longOwner = "平台基础设施与数据库可靠性工程组-张三-值班负责人-20261225"
        let host = host("long", env: "生产环境-华东-可用区A", role: "数据库管理员",
                        owner: longOwner, tags: ["核心交易链路", "标签二"])
        let prefs = HostDisplayPreferences.all
        let rows = prefs.displayRows(for: host)
        #expect(rows.first { $0.attribute == .owner }?.value == longOwner)
        #expect(rows.first { $0.attribute == .env }?.value == "生产环境-华东-可用区A")
        #expect(rows.first { $0.attribute == .tags }?.value == "核心交易链路、标签二")
    }

    @Test("Display preference persists under its own key and is separate from the temporary filter")
    func displayPreferencePersistence() throws {
        let suite = "a2s-m12-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(HostDisplayPreferences.load(from: defaults) == .none)
        var prefs = HostDisplayPreferences()
        prefs.set(.role, true)
        prefs.set(.tags, true)
        #expect(prefs.save(to: defaults))
        #expect(HostDisplayPreferences.load(from: defaults) == prefs)
        #expect(defaults.data(forKey: HostDisplayPreferences.defaultsKey) != nil)

        // A filter change is purely in memory and cannot touch the saved choice.
        var filter = HostAttributeFilter()
        filter.toggle(.env, value: "生产")
        filter.clearAll()
        #expect(HostDisplayPreferences.load(from: defaults) == prefs)

        // Corrupt/old document recovers to the safe default instead of failing.
        defaults.set(Data("not-json".utf8), forKey: HostDisplayPreferences.defaultsKey)
        #expect(HostDisplayPreferences.load(from: defaults) == .none)
        defaults.set(Data("{}".utf8), forKey: HostDisplayPreferences.defaultsKey)
        #expect(HostDisplayPreferences.load(from: defaults) == .none)
    }

    // MARK: Empty states

    @Test("Zero match, no hosts, loading and read failure stay distinct")
    func emptyStatesAreDistinct() {
        let noMatch = HostSidebarEmptyState.resolve(
            available: true, status: "ok", hostsLoaded: true, hostsReadError: nil,
            totalHosts: 7, matchCount: 0, isFirstUse: false)
        #expect(noMatch == .noMatch(total: 7))

        let failed = HostSidebarEmptyState.resolve(
            available: true, status: "ok", hostsLoaded: true, hostsReadError: "HTTP 500",
            totalHosts: 7, matchCount: 0, isFirstUse: false)
        #expect(failed == .readFailed("HTTP 500"),
                "读取失败即使带着筛选也必须显示读取失败，而不是零匹配")

        let loading = HostSidebarEmptyState.resolve(
            available: true, status: "ok", hostsLoaded: false, hostsReadError: nil,
            totalHosts: 0, matchCount: 0, isFirstUse: false)
        #expect(loading == .loading)

        let waiting = HostSidebarEmptyState.resolve(
            available: false, status: "offline", hostsLoaded: true, hostsReadError: nil,
            totalHosts: 0, matchCount: 0, isFirstUse: false)
        #expect(waiting == .waitingService("offline"))

        let firstUse = HostSidebarEmptyState.resolve(
            available: true, status: "ok", hostsLoaded: true, hostsReadError: nil,
            totalHosts: 0, matchCount: 0, isFirstUse: true)
        #expect(firstUse == .firstUse)
        let noHosts = HostSidebarEmptyState.resolve(
            available: true, status: "ok", hostsLoaded: true, hostsReadError: nil,
            totalHosts: 0, matchCount: 0, isFirstUse: false)
        #expect(noHosts == .noHosts)

        let populated = HostSidebarEmptyState.resolve(
            available: true, status: "ok", hostsLoaded: true, hostsReadError: nil,
            totalHosts: 7, matchCount: 2, isFirstUse: false)
        #expect(populated == nil)

        // Zero match with an active filter is still noMatch, never noHosts.
        #expect(noMatch != .noHosts && failed != noMatch && waited(noMatch) != waited(failed))
    }

    private func waited(_ state: HostSidebarEmptyState?) -> String {
        String(describing: state)
    }

    @Test("Locating an active terminal preserves the complete filter and restores it in one step")
    func sidebarActiveTerminalFilterRestoration() {
        let alpha = Agent2SSHNative.Host(name: "alpha", host: "127.0.0.1", group: "folded", env: "dev")
        let beta = Agent2SSHNative.Host(name: "beta", host: "127.0.0.2", tags: ["core"], env: "prod")
        let hosts = [alpha, beta]
        var state = HostSidebarFilterState()
        state.current.query = "  beta "
        state.current.attributes.toggle(.env, value: "prod")
        state.current.attributes.toggle(.tags, value: "core")
        state.current.attributes.toggleUnset(.owner)
        state.current.expanded = true
        state.current.revealedGroup = "previous"
        let original = state.current

        func directory(_ settings: HostSidebarFilterState.Settings) -> HostDirectory {
            HostDirectory(hosts: hosts, groups: [], query: settings.query, attributeFilter: settings.attributes)
        }
        let results = directory(state.current)
        #expect(results.matches.map(\.name) == [beta.name])
        #expect(state.hiddenTerminalHost(beta, in: results) == nil)
        #expect(state.hiddenTerminalHost(alpha, in: results) == alpha)

        state.suspend(revealing: alpha.group)
        #expect(state.current.query.isEmpty)
        #expect(!state.current.attributes.isActive)
        #expect(!state.current.expanded)
        #expect(state.current.revealedGroup == alpha.group)
        #expect(state.hiddenTerminalHost(alpha, in: directory(state.current)) == nil)

        state.current.query = "no matches"
        let empty = directory(state.current)
        #expect(empty.target(alpha.name) == nil)
        #expect(state.hiddenTerminalHost(alpha, in: empty) == alpha)
        state.suspend(revealing: alpha.group)
        state.restore()
        #expect(state.saved == nil)
        #expect(state.current == original)
        #expect(directory(state.current).matches.map(\.name) == [beta.name])
        #expect(state.hiddenTerminalHost(alpha, in: directory(state.current)) == alpha)
    }

    // MARK: Sidebar wiring

    @Test("Sidebar keeps one result list, persistent display fields and the existing batch flow")
    func sidebarWiring() throws {
        let source = try repairSource("Views/HostSidebar.swift")
        #expect(source.contains("attributeFilter: filter"),
                "搜索、分组和属性筛选必须进入同一个 HostDirectory")
        #expect(source.contains("HostAttributeCatalog(hosts: workspace.hosts)"))
        #expect(source.contains("@State private var filters = HostSidebarFilterState()"),
                "临时筛选只能是视图状态")
        #expect(source.contains("HostDisplayPreferences.load()"))
        #expect(source.contains("displayPreferences.save()"))
        #expect(source.contains("HostDirectory.isSectionExpanded(sectionId: section.id, query: search"))
        #expect(source.contains("host-filter-toggle") && source.contains("host-filter-clear-all"))
        #expect(source.contains("host-fields-menu"))
        #expect(source.contains("host-row-"))
        #expect(source.contains("hosts-no-match") && source.contains("hosts-empty")
                && source.contains("emptyState(results)"))
        #expect(source.contains("host-clear-filters"))
        #expect(source.contains("if selecting { toggle(host) } else { open(host.name, false) }"),
                "筛选不得绕过批量选择模式对双击连接的禁用")
        #expect(source.contains("workspace.planBatchDelete(selected: selection"))
        #expect(source.contains("visible.union(missing)"),
                "缺失主机必须作为跳过项报告，而不是说成被筛选隐藏")
    }
}

private extension HostAttributeFilter {
    func toggleCount(for attribute: HostAttribute) -> Int {
        self[attribute].count
    }
}
