import LocDictCore
import SwiftUI

/// The text of the running dictation: settled sentences in the normal color, the one that is
/// still growing pale. The background belongs to `PreviewViewController`.
struct PreviewView: View {
    static let cornerRadius: CGFloat = 12

    let text: LivePreviewText
    /// Size of the text in points. The user sets it.
    let textSize: Double
    @State private var position = ScrollPosition(edge: .bottom)

    var body: some View {
        ScrollView {
            Text(styledText)
                .font(.system(size: textSize))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollPosition($position)
        // While the end is in view, it stays there, also when the window gets another size.
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        // New text leads back to the end, even if the user has scrolled up. Not so a sentence that
        // only turns from pale to normal: that happens in a pause, when the user reads back.
        .onChange(of: text.whole) { position.scrollTo(edge: .bottom) }
        // Larger text is longer: without this, its end would slip out of view.
        .onChange(of: textSize) { position.scrollTo(edge: .bottom) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        // The scroll view covers the background that would move the window.
        .gesture(WindowDragGesture())
        // The window is never active, and the gesture has to work all the same.
        .allowsWindowActivationEvents()
    }

    /// One text, so the pale part continues on the line where the normal one ends.
    private var styledText: AttributedString {
        var running = AttributedString(text.running)
        // Clearly paler than the settled text, and still easy to read: on the material of the
        // window, the system's secondary color is hardly told apart from the primary one.
        running.swiftUI.foregroundColor = .primary.opacity(0.5)
        return AttributedString(text.finished) + running
    }
}
