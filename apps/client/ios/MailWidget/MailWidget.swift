// Shared by the iOS and macOS widget extensions (macos/Runner.xcodeproj
// references this file too).
import SwiftUI
import WidgetKit

/// What the app last wrote to the App Group (AppDelegate "updateWidget").
struct MailEntry: TimelineEntry {
  struct Row: Identifiable {
    let id: Int
    let line: String
    let url: URL?
  }

  let date: Date
  let unread: Int
  let rows: [Row]

  static func load() -> MailEntry {
    let group = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String
    let defaults = group.flatMap { UserDefaults(suiteName: $0) }
    let unread = defaults?.integer(forKey: "unread") ?? 0
    let saved = defaults?.array(forKey: "recent") as? [[String: String]] ?? []
    let rows = saved.prefix(3).enumerated().map { index, row in
      Row(id: index, line: row["line"] ?? "", url: openURL(row))
    }
    return MailEntry(date: Date(), unread: unread, rows: rows)
  }

  /// dailypostbox://open?accountId=…&providerMessageId=…, read by the app's AppDelegate.
  private static func openURL(_ row: [String: String]) -> URL? {
    guard let accountId = row["accountId"], !accountId.isEmpty,
      let messageId = row["providerMessageId"], !messageId.isEmpty
    else { return nil }
    var components = URLComponents()
    components.scheme = "dailypostbox"
    components.host = "open"
    components.queryItems = [
      URLQueryItem(name: "accountId", value: accountId),
      URLQueryItem(name: "providerMessageId", value: messageId),
    ]
    return components.url
  }
}

struct MailProvider: TimelineProvider {
  func placeholder(in context: Context) -> MailEntry {
    MailEntry(date: Date(), unread: 0, rows: [])
  }

  func getSnapshot(in context: Context, completion: @escaping (MailEntry) -> Void) {
    completion(MailEntry.load())
  }

  // The app reloads the timeline whenever the count or rows change.
  func getTimeline(in context: Context, completion: @escaping (Timeline<MailEntry>) -> Void) {
    completion(Timeline(entries: [MailEntry.load()], policy: .never))
  }
}

struct MailWidgetView: View {
  @Environment(\.widgetFamily) private var family
  let entry: MailEntry

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label {
        Text("안 읽은 메일 \(entry.unread)통")
          .font(.headline)
          .foregroundColor(.primary)
      } icon: {
        Image(systemName: entry.unread > 0 ? "envelope.badge" : "envelope")
          .foregroundColor(.accentColor)
      }
      // Small widgets take one tap target only, so they just open the app.
      if family != .systemSmall {
        ForEach(entry.rows) { row in
          if let url = row.url {
            Link(destination: url) { rowText(row.line) }
          } else {
            rowText(row.line)
          }
        }
      }
      Spacer(minLength: 0)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .widgetBackground()
  }

  private func rowText(_ line: String) -> some View {
    Text(line)
      .font(.subheadline)
      .foregroundColor(.secondary)
      .lineLimit(1)
  }
}

extension View {
  @ViewBuilder
  fileprivate func widgetBackground() -> some View {
    if #available(iOS 17.0, macOS 14.0, *) {
      containerBackground(.background, for: .widget)
    } else {
      padding().background(Color(.systemBackgroundCompat))
    }
  }
}

#if os(iOS)
  extension UIColor {
    fileprivate static var systemBackgroundCompat: UIColor { .systemBackground }
  }
#else
  extension NSColor {
    fileprivate static var systemBackgroundCompat: NSColor { .windowBackgroundColor }
  }
#endif

@main
struct MailWidget: Widget {
  var body: some WidgetConfiguration {
    StaticConfiguration(kind: "MailWidget", provider: MailProvider()) { entry in
      MailWidgetView(entry: entry)
    }
    .configurationDisplayName("DailyPostBox")
    .description("안 읽은 메일 수와 최근 메일")
    .supportedFamilies([.systemSmall, .systemMedium])
  }
}
