import SwiftUI

/// Home's Deploys part: every saved watch with where each of its releases stands. Scanned each
/// time Home is shown (read-only); a click opens the watch on the Deploys screen.
struct HomeDeploysSection: View {
    @EnvironmentObject private var store: SessionStore
    @State private var watches = DeployStorage().loadWatches()
    @State private var report: DeployReport?
    @State private var checking = false
    @State private var problem: String?

    var body: some View {
        // A VStack, not a Group: an empty Group is no view, so onAppear would never run.
        VStack(alignment: .leading, spacing: 0) {
            if !watches.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("Deployments").font(.title3.weight(.semibold))
                        Text("\(watches.count)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        if checking {
                            ProgressView().controlSize(.small)
                        } else if let report {
                            Text("checked at \(report.checkedAtText)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { scan() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                            .controlSize(.small)
                            .disabled(checking)
                    }
                    if let problem {
                        Text(problem).font(.callout).foregroundStyle(.red)
                    }
                    VStack(spacing: 0) {
                        ForEach(watches) { watch in
                            row(watch)
                            if watch.id != watches.last?.id { Divider() }
                        }
                    }
                    .background(Color(nsColor: .controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.2), lineWidth: 1))
                }
            }
        }
        .onAppear {
            watches = DeployStorage().loadWatches()
            scan()
        }
    }

    private func row(_ watch: DeployWatch) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "shippingbox").foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(watch.name).fontWeight(.medium).lineLimit(1)
                    if let mark = watch.mark { MarkBadge(mark: mark) }
                }
                ForEach(Array(watch.items.enumerated()), id: \.element) { index, ref in
                    if index > 0 { Divider() }
                    let item = report?.items.first { $0.repo == ref.repo && $0.branch == ref.branch }
                    HStack(spacing: 8) {
                        Text("\(ref.repo) · \(ref.branch.replacingOccurrences(of: "release/", with: ""))")
                            .font(.callout)
                        if let item {
                            let tone = item.error == nil ? item.tone : .red
                            Text(item.error ?? item.stateText ?? item.state)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(tone.color)
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(tone.color.opacity(0.15), in: Capsule())
                                .lineLimit(1)
                        } else if checking {
                            ProgressView().controlSize(.mini)
                        }
                    }
                }
            }
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture { store.showDeploys(watch: watch.name) }
        .help("Open this deployment on the Deployments screen")
    }

    /// One read-only check of every release in every watch.
    private func scan() {
        let refs = Array(Set(watches.flatMap(\.items))).sorted()
        guard !refs.isEmpty, !checking else { return }
        checking = true
        problem = nil
        let arguments = refs.map { "--deploy-status \(Session.shellQuoted($0.argument))" }.joined(separator: " ")
        DeployCommand.run(arguments) { result in
            checking = false
            switch result {
            case .success(let data): report = DeployReport.decode(data)
            case .failure(let failure): problem = failure.message
            }
        }
    }
}
