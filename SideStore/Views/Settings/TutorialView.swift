import SwiftUI

// Ann (2026-12-11): 操作教程合集 — content lives in the
// repo (docs/tutorial.markdown) and is fetched live, so the
// tutorial can be updated without a new build.
struct TutorialView: View
{
    @State private var text: AttributedString?
    @State private var failed = false

    private static let url = URL(string: "https://raw.githubusercontent.com/vaeann/SideStore/LiveContainerSupport/docs/tutorial.markdown")!

    var body: some View
    {
        ScrollView
        {
            if let text
            {
                Text(text)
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

    private func load() async
    {
        do
        {
            var request = URLRequest(url: Self.url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, _) = try await URLSession.shared.data(for: request)
            let markdown = String(decoding: data, as: UTF8.self)
            text = try AttributedString(markdown: markdown, options: .init(interpretedSyntax: .full))
        }
        catch
        {
            failed = true
        }
    }
}
