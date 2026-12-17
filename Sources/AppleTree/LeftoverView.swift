import SwiftUI
import AppKit
import AppleTreeCore

/// Lists ~/Library data of deleted apps and moves the chosen ones to the Trash.
struct LeftoverSection: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var leftovers: LeftoverStore
    @State private var confirming = false
    @State private var expanded: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("leftovers.detail")).font(.system(size: 11)).foregroundStyle(.secondary)
            HStack {
                if leftovers.isSearching {
                    ProgressView().controlSize(.small)
                    Text(leftovers.detail).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(L10n.text("action.cancel")) { leftovers.cancel() }.font(.system(size: 11))
                } else {
                    Button(L10n.text(leftovers.searched ? "leftovers.searchAgain" : "leftovers.search")) { leftovers.search() }
                        .disabled(leftovers.isBusy)
                    Spacer()
                    if leftovers.searched && !leftovers.groups.isEmpty {
                        Text(L10n.format("leftovers.total", leftovers.groups.count.formatted(), SizeText.format(leftovers.totalBytes)))
                            .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                    }
                }
            }
            if let message = leftovers.message {
                Label(message, systemImage: "info.circle").font(.system(size: 11)).foregroundStyle(Theme.accent)
            }
            if leftovers.searched && !leftovers.isSearching {
                if leftovers.groups.isEmpty {
                    Text(L10n.text("leftovers.empty")).font(.system(size: 12)).foregroundStyle(Theme.secondary)
                } else {
                    list
                    HStack {
                        Button(L10n.text(leftovers.selection.count == leftovers.groups.count ? "leftovers.selectNone" : "leftovers.selectAll")) {
                            leftovers.selection = leftovers.selection.count == leftovers.groups.count ? [] : Set(leftovers.groups.map(\.id))
                        }.font(.system(size: 11))
                        Spacer()
                        Button(L10n.format("leftovers.trash", leftovers.selection.count.formatted(), SizeText.format(leftovers.selectedBytes))) {
                            confirming = true
                        }
                        .disabled(leftovers.selection.isEmpty || leftovers.isBusy)
                    }
                    Text(L10n.text("leftovers.note")).font(.system(size: 10)).foregroundStyle(Theme.secondary)
                }
            }
        }
        .font(.system(size: 12, weight: .regular))
        .confirmationDialog(L10n.text("leftovers.confirm.title"), isPresented: $confirming) {
            Button(L10n.format("leftovers.trash", leftovers.selection.count.formatted(), SizeText.format(leftovers.selectedBytes)),
                   role: .destructive) {
                leftovers.trashSelected { await store.refreshAfterCleanup() }
            }
        } message: {
            Text(L10n.text("leftovers.confirm.message"))
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(leftovers.groups) { group in row(group) }
            }.padding(.trailing, 8)
        }
        .frame(height: min(300, CGFloat(leftovers.groups.count) * 60 + CGFloat(expandedRows) * 22))
        .padding(10)
        .background(.white, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.line, lineWidth: 1))
    }

    private var expandedRows: Int {
        leftovers.groups.filter { expanded.contains($0.id) }.reduce(0) { $0 + $1.items.count }
    }

    private func row(_ group: LeftoverGroup) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                Toggle("", isOn: Binding(get: { leftovers.selection.contains(group.id) }, set: { _ in leftovers.toggle(group) }))
                    .labelsHidden().toggleStyle(.checkbox)
                Button {
                    if expanded.contains(group.id) { expanded.remove(group.id) } else { expanded.insert(group.id) }
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Image(systemName: expanded.contains(group.id) ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9)).foregroundStyle(Theme.secondary)
                            Text(group.id).font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        }
                        if group.identifiers != [group.id] {
                            Text(group.identifiers.joined(separator: ", ")).font(.system(size: 10)).foregroundStyle(Theme.secondary)
                                .lineLimit(1).truncationMode(.tail).help(group.identifiers.joined(separator: "\n"))
                        }
                        Text(summary(group)).font(.system(size: 10)).foregroundStyle(Theme.secondary).lineLimit(1)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Spacer(minLength: 8)
                Text((group.sizeIsPartial ? "≥ " : "") + SizeText.format(group.size))
                    .font(.system(size: 11, weight: .semibold, design: .rounded)).monospacedDigit()
                    .help(group.sizeIsPartial ? L10n.text("leftovers.partial") : "")
            }
            if expanded.contains(group.id) {
                ForEach(group.items) { item in
                    HStack(spacing: 8) {
                        Text("~/Library/" + item.location.rawValue + "/" + item.url.lastPathComponent)
                            .font(.system(size: 10, design: .monospaced)).foregroundStyle(Theme.secondary)
                            .lineLimit(1).truncationMode(.middle).help(item.url.path)
                        Spacer(minLength: 8)
                        Text((item.sizeIsPartial ? "≥ " : "") + SizeText.format(item.size)).font(.system(size: 10)).monospacedDigit().foregroundStyle(Theme.secondary)
                        Button { leftovers.reveal(item) } label: { Image(systemName: "magnifyingglass") }
                            .buttonStyle(.plain).help(L10n.text("leftovers.reveal"))
                    }.padding(.leading, 30)
                }
            }
        }
    }

    private func summary(_ group: LeftoverGroup) -> String {
        let places = Array(Set(group.items.map(\.location))).sorted { $0.rawValue < $1.rawValue }.map(\.title).joined(separator: ", ")
        guard let date = group.lastModified else { return places }
        return places + " · " + L10n.format("leftovers.modified", date.formatted(date: .abbreviated, time: .omitted))
    }
}
