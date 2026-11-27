import ArcaeaCore
import SwiftUI

extension CatalogFilter.Query {
    var hasFilters: Bool {
        difficulty != nil || pack != nil || version != nil
    }
}

struct LibraryFilterSheet: View {
    let songs: [Song]
    @Binding var query: CatalogFilter.Query
    @Environment(\.dismiss) private var dismiss

    private var packs: [String] {
        let base = songs.map(\.pack)
        let variants = songs.flatMap { $0.charts.compactMap { $0.variant?.pack } }
        return Set(base + variants).filter { !$0.isEmpty }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var versions: [String] {
        Set(songs.flatMap { $0.charts.map(\.version) })
            .filter { !$0.isEmpty }
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Group {
                        Picker("难度", selection: $query.difficulty) {
                            Text("不限").tag(nil as Difficulty?)
                            ForEach(Difficulty.allCases, id: \.rawValue) { difficulty in
                                Text("\(difficulty.rawValue) · \(difficulty.label)").tag(Optional(difficulty))
                            }
                        }
                        Picker("曲包", selection: $query.pack) {
                            Text("不限").tag(nil as String?)
                            ForEach(packs, id: \.self) { pack in
                                Text(pack).tag(Optional(pack))
                            }
                        }
                        Picker("收录版本", selection: $query.version) {
                            Text("不限").tag(nil as String?)
                            ForEach(versions, id: \.self) { version in
                                Text(version).tag(Optional(version))
                            }
                        }
                    }
                    .pickerStyle(.navigationLink)
                    .listRowBackground(Ink.color(Ink.surface))
                }
                Section {
                    Button("重置筛选") {
                        query = CatalogFilter.Query(text: query.text)
                    }
                    .disabled(!query.hasFilters)
                    .listRowBackground(Ink.color(Ink.surface))
                }
            }
            .scrollContentBackground(.hidden)
            .background(Ink.color(Ink.background).ignoresSafeArea())
            .navigationTitle("筛选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
