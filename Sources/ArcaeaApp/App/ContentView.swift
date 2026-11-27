import ArcaeaCore
import SwiftUI

/// Minimal dark-mode shell displayed while M0 project infrastructure is in place.
struct ContentView: View {
    var body: some View {
        ZStack {
            Ink.color(Ink.background)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 36, weight: .semibold))
                    .foregroundStyle(Ink.color(Ink.primary))

                Text("Arcaea 谱面档案")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Ink.color(Ink.text))

                Text("本地曲库与离线识图资源已就绪")
                    .font(.subheadline)
                    .foregroundStyle(Ink.color(Ink.muted))
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Ink.color(Ink.surface))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Ink.color(Ink.line), lineWidth: 1)
            )
            .padding(24)
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .preferredColorScheme(.dark)
    }
}
