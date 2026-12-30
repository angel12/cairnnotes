import SwiftUI

extension VaultIndex {
  func map(query: String, focus: String?, depth: Int, isolates: Bool) -> GraphMap {
    let paths = documents
    let matches = Set(searchPage(query).paths)
    var ids: [String: UInt32] = [:]
    for (i, path) in paths.enumerated() { ids[path] = UInt32(i) }
    var edges = [GraphEdge]()
    for (i, path) in paths.enumerated() {
      for source in backlinks(path) {
        if let id = ids[source] { edges.append(GraphEdge(a: id, b: UInt32(i))) }
      }
    }
    return graphMap(
      visible: paths.map { matches.contains($0) || $0 == focus },
      edges: edges, focus: focus.flatMap { ids[$0] }, depth: UInt32(depth), isolates: isolates)
  }
}

struct GraphView: View {
  @ObservedObject var library: Library
  @State private var local = false
  @State private var depth = 1
  @State private var query = ""
  @State private var isolates = true
  @State private var list = false
  @State private var zoom = 1.0
  private struct Snapshot {
    let graph: GraphMap
    let paths: [String]
    func name(_ node: GraphPoint) -> String { paths[Int(node.index)] }
  }
  @State private var snapshot: Snapshot?
  @GestureState private var pinch = 1.0
  private var focus: String? { local ? library.selection : nil }
  private struct Request: Equatable {
    let revision: UUID
    let query: String
    let focus: String?
    let depth: Int
    let isolates: Bool
  }
  var body: some View {
    NavigationStack {
      VStack(spacing: 10) {
        Picker("Scope", selection: $local) {
          Text("All notes").tag(false)
          Text("Local").tag(true)
        }.pickerStyle(.segmented).disabled(library.selection == nil)
        HStack {
          TextField("Filter by name, tag: or path:", text: $query).textFieldStyle(.roundedBorder)
          Menu {
            Toggle("Show isolated notes", isOn: $isolates).disabled(local)
            Toggle("List view", isOn: $list)
          } label: {
            Label("Options", systemImage: "slider.horizontal.3").labelStyle(.iconOnly)
          }
        }
        if (try? NoteQuery.parse(query)) == nil {
          Text("Unsupported search. Check operators, quotes, brackets and parentheses.")
            .font(.caption).foregroundStyle(.secondary)
        }
        if let focus {
          Stepper("Depth \(depth) · \(focus)", value: $depth, in: 1...4).lineLimit(1)
        }
        if let snapshot {
          let result = snapshot.graph
          if result.nodes.isEmpty {
            ContentUnavailableView(
              "No matching notes", systemImage: "point.3.connected.trianglepath.dotted")
          } else if list {
            List(result.nodes, id: \.index) { node in
              Button {
                open(snapshot.name(node))
              } label: {
                LabeledContent(snapshot.name(node), value: "\(node.degree) links")
              }
            }
          } else {
            GeometryReader { geo in
              let scale = max(1, min(6, zoom * pinch))
              let size = CGSize(width: geo.size.width * scale, height: geo.size.height * scale)
              ScrollView([.vertical, .horizontal]) {
                drawing(snapshot, size: size)
              }
              .simultaneousGesture(
                MagnifyGesture().updating($pinch) { value, state, _ in state = value.magnification }
                  .onEnded { zoom = max(1, min(6, zoom * $0.magnification)) })
            }
          }
          HStack {
            Text("\(result.nodes.count) of \(result.total) notes · \(result.edges.count) links")
              .foregroundStyle(.secondary).font(.caption)
            Spacer()
            if !list {
              Button("Zoom out", systemImage: "minus.magnifyingglass") { zoom = max(1, zoom - 0.5) }
              Button("Zoom in", systemImage: "plus.magnifyingglass") { zoom = min(6, zoom + 0.5) }
            }
          }.labelStyle(.iconOnly)
          if result.total > result.nodes.count {
            Text("Showing the first 400. Narrow the filter to see other notes.").font(.caption)
          }
        } else {
          ProgressView().frame(maxHeight: .infinity)
        }
      }.padding().navigationTitle("Graph")
        .toolbar { Button("Done") { library.action = nil } }
        .task(
          id: Request(
            revision: library.revision, query: query, focus: focus, depth: depth, isolates: isolates
          )
        ) {
          snapshot = nil
          do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
          let work = Task.detached(priority: .userInitiated) {
            [index = library.index, query, focus, depth, isolates] in
            Snapshot(
              graph: index.map(query: query, focus: focus, depth: depth, isolates: isolates),
              paths: index.documents)
          }
          let next = await work.value
          if !Task.isCancelled { snapshot = next }
        }
    }.frame(minWidth: 320, idealWidth: 780, minHeight: 420, idealHeight: 620)
  }
  private func open(_ path: String) {
    guard library.index.documents.contains(path) else { return }
    library.action = nil
    library.navigate(path)
  }
  private func drawing(_ snapshot: Snapshot, size: CGSize) -> some View {
    let graph = snapshot.graph
    let name = snapshot.name
    let points = graph.nodes.map {
      CGPoint(x: 24 + $0.x * max(1, size.width - 48), y: 24 + $0.y * max(1, size.height - 48))
    }
    return Canvas { context, _ in
      var lines = Path()
      for edge in graph.edges {
        lines.move(to: points[Int(edge.a)])
        lines.addLine(to: points[Int(edge.b)])
      }
      context.stroke(lines, with: .color(.secondary.opacity(0.28)), lineWidth: 1)
      var labels = [CGRect]()
      for (i, node) in graph.nodes.enumerated() {
        let center = points[i]
        let selected = name(node) == library.selection
        let r = selected ? 10.0 : min(9, 4 + sqrt(Double(node.degree)))
        context.fill(
          Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)),
          with: .color(selected ? .orange : (VaultIndex.isInk(name(node)) ? .indigo : .teal)))
        let title = ((name(node) as NSString).lastPathComponent as NSString).deletingPathExtension
        let rect = CGRect(
          x: min(max(0, center.x - 60), max(0, size.width - 120)), y: center.y + 11, width: 120,
          height: 18)
        if selected || !labels.contains(where: { $0.intersects(rect) }) {
          labels.append(rect)
          context.draw(Text(title).font(.caption), in: rect)
        }
      }
    }.frame(width: size.width, height: size.height).contentShape(Rectangle())
      .onTapGesture { point in
        func distance(_ i: Int) -> CGFloat { hypot(point.x - points[i].x, point.y - points[i].y) }
        if let i = points.indices.min(by: { distance($0) < distance($1) }), distance(i) <= 20 {
          open(name(graph.nodes[i]))
        }
      }.accessibilityRepresentation {
        ForEach(graph.nodes, id: \.index) { node in Button(name(node)) { open(name(node)) } }
      }
  }
}
