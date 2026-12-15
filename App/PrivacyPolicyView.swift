import SwiftUI

struct PrivacyPolicyView: View {
    private struct Topic: Identifiable {
        let title: String
        let body: AttributedString

        var id: String { title }
    }

    private static let topics: [Topic] = {
        guard let url = Bundle.main.url(forResource: "PrivacyPolicy", withExtension: "md"),
              let markdown = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return markdown.components(separatedBy: "\n## ").dropFirst().compactMap { section in
            let parts = section.split(separator: "\n", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            let body = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let formatted = try? AttributedString(markdown: body, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
            return Topic(title: String(parts[0]), body: formatted ?? AttributedString(body))
        }
    }()

    static var isAvailable: Bool { !topics.isEmpty }

    var body: some View {
        List {
            if Self.topics.isEmpty {
                ContentUnavailableView("Privacy policy unavailable", systemImage: "hand.raised")
            } else {
                ForEach(Self.topics) { topic in
                    Section(topic.title) {
                        Text(topic.body)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .navigationTitle("Privacy Policy")
        .navigationBarTitleDisplayMode(.inline)
    }
}
