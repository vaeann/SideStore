import SwiftUI

// Ann (2026-12-28): 操作教程说明改美化版 — styled page on
// the same GitHub Pages site as the shortcut guide
// (AltSource docs/tutorial/), opened in the same in-app
// card, so tutorial updates need no new build. The old
// docs/tutorial.markdown text version is retired.
struct TutorialView: View
{
    var body: some View
    {
        #if !os(tvOS)
        if let url = URL(string: "https://vaeann.github.io/AltSource/tutorial/")
        {
            ShortcutGuideCardView(url: url, title: "操作教程说明")
                .navigationBarHidden(true)
        }
        #else
        Text("教程加载失败，请检查网络后重试。")
            .foregroundColor(.secondary)
            .navigationTitle("操作教程说明")
        #endif
    }
}
