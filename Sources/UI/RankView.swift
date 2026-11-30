import SwiftUI

struct RankView: View {
    @EnvironmentObject private var model: AppModel
    @State private var board: RankBoard? = .all

    @State private var actorBoard = ActorBoard.drama

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 640 || (geometry.size.width >= 600 && geometry.size.width > geometry.size.height)
            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                if wide {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(RankBoard.allCases) { item in
                                choice(item.label, selected: board == item) { board = item }
                            }
                            choice("演员榜", selected: board == nil) { board = nil }
                            if board == nil {
                                Divider()
                                ForEach(ActorBoard.allCases) { item in
                                    choice(item.title, selected: item == actorBoard) { actorBoard = item }
                                }
                            }
                        }.padding(10)
                    }.frame(width: min(180, geometry.size.width * 0.25))
                } else {
                    VStack(spacing: 8) {
                        Picker("榜单", selection: $board) {
                            ForEach(RankBoard.allCases) { Text($0.label).tag(Optional($0)) }
                            Text("演员榜").tag(nil as RankBoard?)
                        }.pickerStyle(.segmented)
                        if board == nil {
                            Picker("演员榜类型", selection: $actorBoard) {
                                ForEach(ActorBoard.allCases) { Text($0.title).tag($0) }
                            }.pickerStyle(.segmented)
                        }
                    }.padding(.horizontal, 16).padding(.vertical, 8)
                }
                if wide { Divider() }
                if let board { DramaRankList(board: board).id(board) }
                else { ActorRankEntries(board: actorBoard).id(actorBoard) }
            }
        }
        .appBackground(model.appearance).navigationTitle("榜单").navigationBarTitleDisplayMode(.inline).secondaryPage()
    }

    private func choice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if selected { Image(systemName: "checkmark") }
            }.padding(.horizontal, 10).frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .foregroundStyle(selected ? model.appearance.accent : model.appearance.ink)
        .background(selected ? model.appearance.soft : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct DramaRankList: View {
    let board: RankBoard
    @EnvironmentObject private var model: AppModel
    @State private var entries: [RankEntry] = []
    @State private var page = 0
    @State private var totalPages = 0
    @State private var loading = false
    @State private var error: String?
    @State private var request: Task<Void, Never>?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(entries) { entry in
                    NavigationLink { DetailView(drama: entry.drama) } label: { row(entry) }.buttonStyle(.plain)
                        .accessibilityIdentifier("rank.series.\(entry.id)")
                        .onAppear { if entry.id == entries.last?.id { loadMore() } }
                }
                if let error { FailureView(message: error) { self.error = nil; loadMore() } }
                if loading { ProgressView().frame(maxWidth: .infinity).padding(20) }
            }.padding(16)
        }
        .onAppear { if entries.isEmpty && !loading { reset() } }
        .onDisappear { request?.cancel(); loading = false }
    }

    private func row(_ entry: RankEntry) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(entry.rank > 0 ? String(entry.rank) : "–").font(.headline.monospacedDigit()).frame(width: 32)
                .foregroundStyle((1...3).contains(entry.rank) ? model.appearance.accent : model.appearance.muted)
            PosterView(drama: entry.drama).frame(width: 76)
            VStack(alignment: .leading, spacing: 5) {
                Text(entry.drama.title).font(.subheadline.weight(.semibold)).foregroundStyle(model.appearance.ink).lineLimit(2).multilineTextAlignment(.leading)
                let facts = [entry.heat, entry.drama.episodeCount > 0 ? "全 \(entry.drama.episodeCount) 集" : ""].filter { !$0.isEmpty }.joined(separator: " · ")
                if !facts.isEmpty { Text(facts).font(.caption).foregroundStyle(model.appearance.accent).lineLimit(1) }
                if !entry.drama.summary.isEmpty { Text(entry.drama.summary).font(.caption).foregroundStyle(model.appearance.muted).lineLimit(2).multilineTextAlignment(.leading) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.contentShape(Rectangle())
    }

    private func reset() {
        request?.cancel(); entries = []; page = 0; totalPages = 0; error = nil; loading = false
        load(board: board, page: 1)
    }

    private func loadMore() {
        guard !loading, error == nil, page == 0 || page < totalPages else { return }
        load(board: board, page: page + 1)
    }

    private func load(board: RankBoard, page next: Int) {
        loading = true
        request = Task {
            do {
                let result = try await DramaAPI.shared.rank(board: board, page: next)
                try Task.checkCancellation()
                guard board == self.board else { return }
                let known = Set(entries.map(\.id))
                entries += result.entries.filter { !known.contains($0.id) }
                page = result.page; totalPages = result.totalPages; loading = false
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                loading = false; self.error = friendlyError(error)
            }
        }
    }
}

private struct ActorRankEntries: View {
    let board: ActorBoard
    @EnvironmentObject private var model: AppModel
    @State private var actors: [RankedActor] = []
    @State private var next: ActorRankCursor?
    @State private var loaded = false
    @State private var loading = false
    @State private var error: String?
    @State private var request = UUID()
    @State private var finishedRequest: UUID?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(actors) { actor in
                    NavigationLink { SearchView(initialQuery: actor.name) } label: {
                        HStack(spacing: 12) {
                            Text(String(actor.rank)).font(.headline.monospacedDigit()).frame(minWidth: 30)
                            AsyncImage(url: actor.avatar) { phase in
                                if let image = phase.image { image.resizable().scaledToFill() }
                                else { Text(String(actor.name.prefix(1))).foregroundStyle(model.appearance.accent) }
                            }.frame(width: 50, height: 50).background(model.appearance.soft, in: Circle()).clipShape(Circle())
                            VStack(alignment: .leading, spacing: 4) {
                                Text(actor.name).font(.headline)
                                if !actor.popularity.isEmpty { Text(actor.popularity).font(.caption).foregroundStyle(model.appearance.accent) }
                                if !actor.intro.isEmpty { Text(actor.intro).font(.caption).foregroundStyle(model.appearance.muted).lineLimit(2) }
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(model.appearance.muted)
                        }.multilineTextAlignment(.leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityHint("搜索演员作品").accessibilityIdentifier("rank.actor.\(actor.id)")
                }
                if let error {
                    FailureView(message: error) { request = UUID() }
                } else if loading {
                    ProgressView().frame(maxWidth: .infinity).padding()
                } else if next != nil {
                    Button("加载更多演员") { request = UUID() }.frame(maxWidth: .infinity, minHeight: 44)
                } else if loaded && actors.isEmpty {
                    Text("暂无演员榜数据").foregroundStyle(model.appearance.muted).frame(maxWidth: .infinity)
                }
            }.padding(16)
        }
        .task(id: request) {
            guard finishedRequest != request, !loaded || next != nil else { return }
            loading = true
            error = nil
            let ticket = request
            defer {
                if !Task.isCancelled {
                    loading = false
                    finishedRequest = ticket
                }
            }
            do {
                let result = try await CommunityCatalog.actors(board, cursor: next)
                try Task.checkCancellation()
                let known = Set(actors.map(\.id))
                actors += result.actors.filter { !known.contains($0.id) }
                next = result.next
                loaded = true
            } catch { if !Task.isCancelled { self.error = friendlyError(error) } }
        }
    }
}
