import SwiftUI

// Ann (2026-12-11): 操作教程合集 — content lives in the
// repo (docs/tutorial.markdown) and is fetched live, so
// the tutorial can be updated without a new build.
struct TutorialView: View
{
    @State private var lines: [String]?
    @State private var failed = false

    private static let url = URL(string: "https://raw.githubusercontent.com/vaeann/SideStore/LiveContainerSupport/docs/tutorial.markdown")!

    var body: some View
    {
        ScrollView
        {
            if let lines
            {
                VStack(alignment: .leading, spacing: 8)
                {
                    ForEach(Array(lines.enumerated()), id: \.offset)
                    { _, line in
                        row(line)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .textSelection(.enabled)
            }
            else if failed
            {
                Text("教程加载失败，请检查网络后重试。")
                    .foregroundColor(.secondary)
                    .padding()
            }
            else
            {
                ProgressView()
                    .padding(.top, 40)
            }
        }
        .navigationTitle("操作教程合集")
        .task { await load() }
    }

    @ViewBuilder
    private func row(_ line: String) -> some View
    {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty
        {
            Spacer().frame(height: 4)
        }
        else if trimmed.hasPrefix("# ")
        {
            Text(String(trimmed.dropFirst(2)))
                .font(.title2.bold())
                .padding(.bottom, 4)
        }
        else if trimmed.hasPrefix("## ")
        {
            Text(String(trimmed.dropFirst(3)))
                .font(.headline)
                .padding(.top, 12)
        }
        else if trimmed.hasPrefix("- ")
        {
            HStack(alignment: .top, spacing: 6)
            {
                Text("•")
                Text(inline(String(trimmed.dropFirst(2))))
            }
            .padding(.leading, line.hasPrefix(" ") ? 16 : 0)
        }
        else
        {
            Text(inline(trimmed))
        }
    }

    private func inline(_ text: String) -> AttributedString
    {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }

    private func load() async
    {
        do
        {
            var request = URLRequest(url: Self.url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, _) = try await URLSession.shared.data(for: request)
            lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        }
        catch
        {
            failed = true
        }
    }
}
