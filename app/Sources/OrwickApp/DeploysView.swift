import SwiftUI

/// The Deploys screen: pick repos, pick their releases, Scan, and see for each release
/// the merged pull requests and how far Jenkins has taken its latest commit. Read-only.
struct DeploysView: View {
    @EnvironmentObject private var store: SessionStore
    private let storage = DeployStorage()

    @State private var repos: [DeployRepo] = []
    @State private var filter = ""
    @State private var chosenRepos: Set<String> = []
    @State private var releases: [String: [String]] = [:]
    @State private var releaseErrors: [String: String] = [:]
    @State private var ticked: Set<DeployRef> = []
    @State private var watches: [DeployWatch] = []
    @State private var results: [DeployRef: DeployItem] = [:]   // the last answer for each release
    @State private var checkedAt: [DeployRef: String] = [:]
    @State private var checking: Set<DeployRef> = []             // releases being checked now
    @State private var shown: [DeployRef] = []                   // the releases on screen
    @State private var loadingRepos = false
    @State private var loadingReleases = 0
    @State private var problem: String?
    @State private var naming = false
    @State private var watchName = ""
    @State private var renaming: DeployWatch?    // the deploy the name sheet renames; nil: saving a new one
    @State private var openWatch: DeployWatch?   // the saved watch shown; nil: a new selection
    @State private var editing = false           // the open watch's repos and releases are ticked to change
    @State private var autoCheck = false         // Scan again every few minutes until every release is finished
    @State private var everyMinutes = 5
    @State private var autoNote: String?
    @State private var target = ""              // the target release, e.g. 6.00.09

    /// A saved watch is shown read-only: nothing is ticked until Edit.
    private var viewingWatch: Bool { openWatch != nil && !editing }

    private var busy: Bool { loadingRepos || loadingReleases > 0 || !checking.isEmpty }

    var body: some View {
        HStack(spacing: 0) {
            left
                .frame(width: 290)
            Divider()
            right
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("Orwick")
        .navigationSubtitle("Deployments")
        .onAppear(perform: start)
        .task(id: "\(autoCheck)-\(everyMinutes)") { await checkRegularly() }
        .sheet(isPresented: $naming) { nameSheet }
    }

    // MARK: Left: watches and repos

    private var left: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !watches.isEmpty {
                Text("Deployments").font(.callout.weight(.semibold)).padding([.horizontal, .top], 12)
                ForEach(watches) { watch in
                    Button { open(watch) } label: {
                        HStack {
                            Image(systemName: "shippingbox")
                            Text(watch.name).lineLimit(1)
                            if let mark = watch.mark { MarkBadge(mark: mark) }
                            Spacer()
                            Text("\(watch.items.count)").foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .background(openWatch?.name == watch.name ? Color.accentColor.opacity(0.18) : .clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(editing)
                    .contextMenu {
                        Button("Rename…") { rename(watch) }
                        Button("Delete", role: .destructive) { delete(watch) }
                    }
                }
                Divider().padding(.top, 8)
            }
            Text("1. Repos").font(.callout.weight(.semibold)).padding([.horizontal, .top], 12)
            TextField("Filter", text: $filter)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 12).padding(.vertical, 6)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(shownRepos) { repo in
                        Toggle(isOn: repoBinding(repo.repo)) {
                            HStack(spacing: 6) {
                                Text(repo.repo)
                                if repo.job == nil { Text("no Jenkins job").font(.caption) }
                            }
                            .foregroundStyle(repo.job == nil ? .secondary : .primary)
                        }
                        .toggleStyle(.checkbox)
                        .padding(.horizontal, 12)
                    }
                }
            }
        }
    }

    private var shownRepos: [DeployRepo] {
        let text = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return text.isEmpty ? repos : repos.filter { $0.repo.lowercased().contains(text) }
    }

    private func repoBinding(_ repo: String) -> Binding<Bool> {
        Binding(
            get: { chosenRepos.contains(repo) },
            set: { on in
                if viewingWatch { startNew() }   // ticking outside Edit starts a new watch
                if on {
                    chosenRepos.insert(repo)
                    if let targetBranch { ticked.insert(DeployRef(repo: repo, branch: targetBranch)) }
                    loadReleases(for: [repo])
                } else {
                    chosenRepos.remove(repo)
                    ticked = ticked.filter { $0.repo != repo }
                }
            })
    }

    // MARK: Right: releases and results

    private var right: some View {
        VStack(alignment: .leading, spacing: 0) {
            actionBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let problem {
                        Text(problem).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                    releasePicker
                    if let autoNote {
                        Text(autoNote).font(.callout).foregroundStyle(.green)
                    }
                    if shown.contains(where: checking.contains) {
                        Text("Checking Jenkins and Bitbucket…").font(.callout).foregroundStyle(.secondary)
                    } else if let oldest = shown.compactMap({ checkedAt[$0] }).min() {
                        Text("Checked at \(DeployDates.clock(oldest) ?? oldest)").font(.callout).foregroundStyle(.secondary)
                    }
                    // A card per release at once; the last answer (or a spinner) until the new one comes.
                    ForEach(shown, id: \.self) { ref in
                        if let item = results[ref] {
                            ItemCard(item: item, loading: checking.contains(ref))
                        } else {
                            LoadingCard(ref: ref, loading: checking.contains(ref))
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var actionBar: some View {
        HStack(spacing: 8) {
            Button { scan(scanItems) } label: { Label("Scan", systemImage: "magnifyingglass") }
                .disabled(busy || scanItems.isEmpty)
                .help("Check the releases in Jenkins and Bitbucket (read-only)")
            Button { analyze(shown) } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(busy || shown.isEmpty)
                .help("Run the last Scan again")
            if let watch = openWatch {
                if editing {
                    Button { save(watch) } label: { Label("Save", systemImage: "checkmark") }
                        .disabled(busy || ticked.isEmpty)
                        .help("Save the ticked releases to “\(watch.name)”")
                    Button("Cancel") { show(watch) }
                        .disabled(busy)
                } else {
                    Button { edit(watch) } label: { Label("Edit", systemImage: "pencil") }
                        .disabled(busy)
                        .help("Tick and untick this deployment's repos and releases, then Save")
                    Picker("Mark", selection: markBinding(watch)) {
                        Text("—").tag(DeployMark?.none)
                        ForEach(DeployMark.allCases, id: \.self) { Text($0.title).tag(DeployMark?.some($0)) }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .help("Mark this deployment as in QA or in production (your mark; Jenkins doesn't set it)")
                }
            } else {
                Button {
                    watchName = ""
                    renaming = nil
                    naming = true
                } label: { Label("Save deployment…", systemImage: "shippingbox") }
                    .disabled(busy || ticked.isEmpty)
                    .help("Save the ticked releases under a name, to open them again later")
            }
            Divider().frame(height: 18)
            Toggle("Check every", isOn: $autoCheck)
                .toggleStyle(.checkbox)
                .disabled(shown.isEmpty && !autoCheck)
                .help("Scan again by itself until every release is deployed, failed or stopped (only while this screen is open)")
                .onChange(of: autoCheck) { if autoCheck { autoNote = nil } }
            Picker("", selection: $everyMinutes) {
                ForEach([1, 2, 5, 10, 15, 30], id: \.self) { Text("\($0) min").tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            if busy { ProgressView().controlSize(.small) }
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var sortedTicked: [DeployRef] { ticked.sorted() }

    /// A name that isn't empty and no other deploy has.
    private var nameIsFree: Bool {
        let name = watchName.trimmingCharacters(in: .whitespaces)
        return !name.isEmpty && !watches.contains { $0.name == name && $0.name != renaming?.name }
    }

    private func rename(_ watch: DeployWatch) {
        renaming = watch
        watchName = watch.name
        naming = true
    }

    /// Setting the mark saves it at once.
    private func markBinding(_ watch: DeployWatch) -> Binding<DeployMark?> {
        Binding(get: { openWatch?.mark },
                set: { mark in
                    let changed = watch.marked(mark)
                    storage.saveWatch(changed)
                    watches = storage.loadWatches()
                    openWatch = changed
                })
    }

    /// The target release as a deploy keeps it: 6.00.09, or nil.
    private var savedTarget: String? { targetBranch.map { $0.replacingOccurrences(of: "release/", with: "") } }

    /// What Scan checks: the open watch as saved, or the ticked releases.
    private var scanItems: [DeployRef] { viewingWatch ? openWatch?.items ?? [] : sortedTicked }

    @ViewBuilder private var releasePicker: some View {
        if let watch = openWatch, !editing {
            HStack(spacing: 8) {
                Text("Deployment: \(watch.name)").font(.callout.weight(.semibold))
                Button { rename(watch) } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless)
                    .help("Rename this deployment")
                if let mark = watch.mark { MarkBadge(mark: mark) }
            }
            targetField
            VStack(alignment: .leading, spacing: 2) {
                ForEach(watch.items, id: \.self) { ref in
                    Text("\(ref.repo) · \(ref.branch.replacingOccurrences(of: "release/", with: ""))").font(.callout)
                }
            }
        } else {
            targetField
            newSelection
        }
    }

    /// The release every ticked repo should have: ticked for each repo, and flagged where it's missing.
    private var targetField: some View {
        HStack(spacing: 8) {
            Text("Target release").font(.callout.weight(.semibold))
            TextField("e.g. 6.00.09 (optional)", text: $target)
                .textFieldStyle(.roundedBorder)
                .frame(width: 180)
                .onChange(of: target) { if !viewingWatch { aimAtTarget() } }
                .onSubmit { if viewingWatch, let openWatch { retarget(openWatch) } }
            if viewingWatch {
                Text("Enter: every repo of this deployment moves to it, and it's scanned")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// Moves every repo of the watch to the target release, saves the watch and scans it: what runs,
    /// what hasn't started, and which repos have no such release yet.
    private func retarget(_ watch: DeployWatch) {
        guard let targetBranch else { return }
        var repos: [String] = []
        for ref in watch.items where !repos.contains(ref.repo) { repos.append(ref.repo) }
        let changed = DeployWatch(name: watch.name, items: repos.map { DeployRef(repo: $0, branch: targetBranch) },
                                  target: savedTarget, mark: watch.mark)
        storage.saveWatch(changed)
        watches = storage.loadWatches()
        show(changed)
        scan(changed.items)
    }

    /// release/6.00.09 for "6.00.09" (or "release/6.00.09"); nil when no target is set.
    private var targetBranch: String? {
        let text = target.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return text.hasPrefix("release/") ? text : "release/" + text
    }

    /// Each ticked repo gets the target release ticked instead of what it had.
    private func aimAtTarget() {
        guard let targetBranch else { return }
        ticked = Set(chosenRepos.map { DeployRef(repo: $0, branch: targetBranch) })
    }

    /// Whether the repo's releases are loaded and the target release isn't among them.
    private func missesTarget(_ repo: String) -> Bool {
        guard let targetBranch, let listed = releases[repo] else { return false }
        return !listed.contains(targetBranch)
    }

    @ViewBuilder private var newSelection: some View {
        if chosenRepos.isEmpty {
            Text("Tick one or more repos on the left, then pick their releases here.").foregroundStyle(.secondary)
        } else {
            Text("2. Releases").font(.callout.weight(.semibold))
            ForEach(chosenRepos.sorted(), id: \.self) { repo in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(repo).font(.callout.weight(.semibold))
                        if missesTarget(repo), let targetBranch {
                            Text("⚠ no \(targetBranch) yet").font(.callout.weight(.semibold)).foregroundStyle(.orange)
                        }
                    }
                    if let message = releaseErrors[repo] {
                        Text(message).font(.callout).foregroundStyle(.red)
                    } else if releases[repo] == nil {
                        Text("Loading…").font(.callout).foregroundStyle(.secondary)
                    } else {
                        FlowLayout(spacing: 6) {
                            ForEach(branches(of: repo), id: \.self) { branch in
                                let ref = DeployRef(repo: repo, branch: branch)
                                Toggle(isOn: tickBinding(ref)) { Text(branch.replacingOccurrences(of: "release/", with: "")) }
                                    .toggleStyle(.checkbox)
                                    .help(branch)
                            }
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(RepoBox())
            }
        }
    }

    /// The repo's releases, plus ticked ones that are older than the list.
    private func branches(of repo: String) -> [String] {
        let listed = releases[repo] ?? []
        return listed + ticked.filter { $0.repo == repo && !listed.contains($0.branch) }.map(\.branch).sorted()
    }

    private func tickBinding(_ ref: DeployRef) -> Binding<Bool> {
        Binding(get: { ticked.contains(ref) },
                set: { if $0 { ticked.insert(ref) } else { ticked.remove(ref) } })
    }

    // MARK: Actions

    private func start() {
        watches = storage.loadWatches()
        // Entering the screen checks every saved deploy once; clicking one then only shows it.
        analyze(Array(Set(watches.flatMap(\.items))).sorted())
        if let name = store.deployWatchToOpen, let watch = watches.first(where: { $0.name == name }) {
            open(watch)
        }
        store.deployWatchToOpen = nil
        loadingRepos = true
        DeployCommand.run("--deploy-repos") { result in
            loadingRepos = false
            switch result {
            case .success(let data):
                repos = (try? JSONDecoder().decode(DeployRepoList.self, from: data))?.repos ?? []
            case .failure(let failure): problem = failure.message
            }
        }
    }

    /// Fetches the releases of repos not loaded yet; a repo with nothing ticked gets its newest ticked.
    private func loadReleases(for names: [String]) {
        let wanted = names.filter { releases[$0] == nil }
        guard !wanted.isEmpty else { return }
        loadingReleases += 1
        let arguments = wanted.map { "--deploy-releases \(Session.shellQuoted($0))" }.joined(separator: " ")
        DeployCommand.run(arguments) { result in
            loadingReleases -= 1
            switch result {
            case .success(let data):
                guard let answer = try? JSONDecoder().decode(DeployReleases.self, from: data) else { return }
                for (repo, list) in answer.releases {
                    releases[repo] = list
                    releaseErrors[repo] = nil
                    if !ticked.contains(where: { $0.repo == repo }), let newest = list.first {
                        ticked.insert(DeployRef(repo: repo, branch: newest))
                    }
                }
                for (repo, message) in answer.errors ?? [:] { releaseErrors[repo] = message }
            case .failure(let failure): problem = failure.message
            }
        }
    }

    /// Shows these releases and checks them.
    private func scan(_ refs: [DeployRef]) {
        shown = refs
        analyze(refs)
    }

    /// Checks these releases (read-only); the answers replace the last ones.
    private func analyze(_ refs: [DeployRef]) {
        guard !refs.isEmpty else { return }
        checking.formUnion(refs)
        problem = nil
        let arguments = refs.map { "--deploy-status \(Session.shellQuoted($0.argument))" }.joined(separator: " ")
        DeployCommand.run(arguments) { result in
            checking.subtract(refs)
            switch result {
            case .success(let data):
                if let fresh = DeployReport.decode(data) {
                    for item in fresh.items {
                        let ref = DeployRef(repo: item.repo, branch: item.branch)
                        results[ref] = item
                        checkedAt[ref] = fresh.checkedAt
                    }
                    let onScreen = shown.compactMap { results[$0] }
                    if autoCheck && onScreen.count == shown.count && onScreen.allSatisfy(\.isFinished) {
                        autoCheck = false
                        autoNote = "Every release is finished, so the automatic check stopped."
                    }
                } else {
                    problem = "Orwick's answer wasn't understood."
                }
            case .failure(let failure): problem = failure.message
            }
        }
    }

    /// While "Check every" is on: Scan the last releases again every few minutes. Switching it off,
    /// changing the minutes, or leaving the screen cancels the wait.
    private func checkRegularly() async {
        guard autoCheck else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(everyMinutes * 60))
            if Task.isCancelled { return }
            if !busy && !shown.isEmpty { analyze(shown) }
        }
    }

    /// Shows a saved deploy with the answers already in hand; only releases never checked are checked
    /// now. Its repos stay unticked until Edit.
    private func open(_ watch: DeployWatch) {
        show(watch)
        shown = watch.items
        analyze(watch.items.filter { results[$0] == nil && !checking.contains($0) })
    }

    /// The watch, read-only.
    private func show(_ watch: DeployWatch) {
        openWatch = watch
        target = watch.target ?? ""
        editing = false
        ticked = []
        chosenRepos = []
    }

    private func edit(_ watch: DeployWatch) {
        target = watch.target ?? ""
        ticked = Set(watch.items)
        chosenRepos = Set(watch.items.map(\.repo))
        editing = true
        loadReleases(for: chosenRepos.sorted())
    }

    private func save(_ watch: DeployWatch) {
        let changed = DeployWatch(name: watch.name, items: sortedTicked, target: savedTarget, mark: watch.mark)
        storage.saveWatch(changed)
        watches = storage.loadWatches()
        open(changed)
    }

    /// A new, unsaved selection.
    private func startNew() {
        autoCheck = false
        target = ""
        openWatch = nil
        editing = false
        ticked = []
        chosenRepos = []
        shown = []
    }

    private func delete(_ watch: DeployWatch) {
        storage.deleteWatch(named: watch.name)
        watches = storage.loadWatches()
        if openWatch?.name == watch.name { startNew() }
    }

    private var nameSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(renaming == nil ? "Save deployment" : "Rename deployment").font(.title2.weight(.bold))
            Text(renaming == nil ? "Saves the ticked repos and releases under this name. Click it later to see and scan them."
                                 : "Its repos, releases, target and mark stay as they are.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("e.g. 6.00.09 rollout", text: $watchName).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { naming = false }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    let name = watchName.trimmingCharacters(in: .whitespaces)
                    let watch: DeployWatch
                    if let old = renaming {
                        watch = DeployWatch(name: name, items: old.items, target: old.target, mark: old.mark)
                        storage.deleteWatch(named: old.name)
                    } else {
                        watch = DeployWatch(name: name, items: sortedTicked, target: savedTarget)
                    }
                    storage.saveWatch(watch)
                    watches = storage.loadWatches()
                    if renaming == nil || openWatch?.name == renaming?.name { open(watch) }
                    naming = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!nameIsFree)
            }
            if !nameIsFree, !watchName.trimmingCharacters(in: .whitespaces).isEmpty {
                Text("A deployment with this name exists already.").font(.callout).foregroundStyle(.orange)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}

extension DeployTone {
    var color: Color {
        switch self {
        case .blue: return .blue
        case .orange: return .orange
        case .green: return .green
        case .red: return .red
        case .grey: return .secondary
        }
    }
}

/// One repo + release: state badge, Jenkins stages, and the merged pull requests.
private struct ItemCard: View {
    let item: DeployItem
    var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(item.title).font(.headline)
                if loading { ProgressView().controlSize(.small) }
                if let link = item.jenkinsLink {
                    Link("Open in Jenkins", destination: link).font(.callout)
                }
                Spacer()
            }
            if let error = item.error {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else {
                badge
                if let stages = item.run?.stages, !stages.isEmpty {
                    FlowLayout(spacing: 4) {
                        ForEach(Array(stages.enumerated()), id: \.offset) { _, stage in chip(stage) }
                    }
                }
                if let note = item.notBuiltNote {
                    Text(note).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(item.prs ?? []) { pr in prRow(pr) }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(RepoBox())
    }

    private var badge: some View {
        HStack(spacing: 5) {
            if item.state == "running" { ProgressView().controlSize(.mini) }
            Text(item.stateText ?? item.state).font(.callout.weight(.semibold))
        }
        .foregroundStyle(item.tone.color)
        .padding(.horizontal, 10).padding(.vertical, 3)
        .background(item.tone.color.opacity(0.15), in: Capsule())
    }

    private func chip(_ stage: DeployStage) -> some View {
        let tone: DeployTone = stage.symbol == "✓" ? .green : stage.symbol == "✗" ? .red
            : stage.symbol == "⏸" ? .orange : stage.symbol == "●" ? .blue : .grey
        return Text("\(stage.symbol) \(stage.name)")
            .font(.caption)
            .foregroundStyle(tone.color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(tone.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
            .help(stage.duration.map { "\(stage.name): \($0)" } ?? stage.name)
    }

    @ViewBuilder private func prRow(_ pr: DeployPR) -> some View {
        let mine = pr.mine ?? false
        let parts = ["#\(pr.id) \(pr.title)", pr.author, pr.mergedAt.flatMap(DeployDates.day).map { "merged \($0)" }]
        let row = HStack(spacing: 6) {
            Text(parts.compactMap { $0 }.joined(separator: " — "))
                .fontWeight(mine ? .bold : .regular)
                .lineLimit(2)
            Spacer(minLength: 8)
            if let inRun = pr.inRun {
                Text(inRun ? "✓ in run" : "not in run yet").foregroundStyle(inRun ? Color.green : Color.secondary)
            }
        }
        .font(.callout)
        .contentShape(Rectangle())
        if let url = pr.url.flatMap(URL.init(string:)) {
            Button { NSWorkspace.shared.open(url) } label: { row }.buttonStyle(.plain)
        } else {
            row
        }
    }
}

/// "QA" or "Prod" on a deploy.
struct MarkBadge: View {
    let mark: DeployMark

    var body: some View {
        Text(mark.title)
            .font(.caption.weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(mark.tone.color, in: Capsule())
    }
}

/// One repo's box: a solid background and a border, so repos stand apart.
private struct RepoBox: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1))
    }
}

/// A release whose first answer hasn't come yet: its title and a spinner.
private struct LoadingCard: View {
    let ref: DeployRef
    let loading: Bool

    var body: some View {
        HStack(spacing: 10) {
            Text("\(ref.repo) · \(ref.branch.replacingOccurrences(of: "release/", with: ""))").font(.headline)
            if loading {
                ProgressView().controlSize(.small)
                Text("Loading…").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(RepoBox())
    }
}

/// Left-to-right items that wrap onto new lines when the row is full.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let laid = arrange(bounds.width, subviews)
        for (subview, point) in zip(subviews, laid.points) {
            subview.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        var points: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += lineHeight + spacing; lineHeight = 0 }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (CGSize(width: widest, height: y + lineHeight), points)
    }
}
