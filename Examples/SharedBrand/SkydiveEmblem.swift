// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import SwiftUI

/// Use the same transparent compass emblem in compact and full-size views.
struct SkydiveEmblem: View {
    let size: CGFloat
    var compact = false

    var body: some View {
        Image(compact ? "SkydiveIcon" : "SkydiveHero")
            .resizable()
            .frame(width:size,height:size)
            .scaleEffect(compact ? 1.14 : 1.18)
            .accessibilityLabel("Skydive")
    }
}
