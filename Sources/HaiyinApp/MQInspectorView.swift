import HaiyinCore
import SwiftUI

@MainActor @Observable
final class MQInspectorModel {
  var kind: MQEventFilterKind = .all
  var expanded: Set<String> = []
  private(set) var stream: MQEventStream?

  func apply(_ next: MQEventStream) {
    guard stream != next else { return }
    stream = next
    expanded.formIntersection(next.recentEvents.map(\.id))
  }

  func poll() async throws {
    while !Task.isCancelled {
      let next = await Task.detached(priority: .utility) { MQEventStream.loadAll() }.value
      try Task.checkCancellation()
      apply(next)
      try await Task.sleep(for: .milliseconds(2500))
    }
  }
}

struct MQInspectorView: View {
  @Environment(Collab.self) private var collab

  var body: some View {
    @Bindable var model = collab.inspectorEvents
    VStack(spacing: 0) {
      MQFilterBar(selection: $model.kind)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
      Divider()
      ScrollView {
        if let stream = model.stream {
          let events = stream.filteredEvents(kind: model.kind, query: "")
          if events.isEmpty {
            Text(stream.recentEvents.isEmpty ? "暂无事件" : "最近事件中没有该类型")
              .font(.callout)
              .foregroundStyle(.secondary)
              .padding(.top, 28)
          } else {
            LazyVStack(spacing: 0) {
              ForEach(events, id: \.id) { event in
                eventRow(event, model: model)
                Divider()
              }
            }
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .task { try? await model.poll() }
  }

  private func eventRow(_ event: MQEvent, model: MQInspectorModel) -> some View {
    let expanded = model.expanded.contains(event.id)
    let time = HaiyinTime.parse(event.ts).map { MQTimeFormat.clock($0) } ?? event.ts
    return VStack(spacing: 0) {
      Button {
        if expanded { model.expanded.remove(event.id) } else { model.expanded.insert(event.id) }
      } label: {
        VStack(alignment: .leading, spacing: 5) {
          HStack(spacing: 4) {
            Text(time)
              .monospacedDigit()
              .foregroundStyle(.secondary)
              .fixedSize()
            mqKindBadge(event.kind, tint: mqKindTint(event.kind))
            if event.priority == .urgent {
              Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(DS.stateError)
                .help("紧急")
            }
            Text(event.from).truncationMode(.middle)
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            Text(event.to.isEmpty ? "—" : event.to.joined(separator: ", "))
              .foregroundStyle(.secondary)
              .truncationMode(.middle)
          }
          .font(.system(size: 11))
          Text(event.summary)
            .font(.system(size: 12.5))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(expanded ? DS.selectedFill : Color.clear)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      if expanded { MQEventDetails(ev: event, compact: true) }
    }
  }
}
