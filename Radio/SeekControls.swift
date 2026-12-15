import SwiftUI

/// The hover controls on a playing stream's artwork: `[rewind] [stop]` in one centred row.
/// The pair is centred together. The rewind button is always laid out — greyed out until
/// there's buffered history — so nothing shifts when it becomes available. Returning to live is done from the channel badge's behind-live
/// label (and the next-track media key), not from here.
///
/// The stop glyph is a plain image: a tap on it falls through to the parent's play/stop
/// `onTapGesture`. The rewind control is a `Button`, which takes the tap instead.
struct SeekControls: View {
    @EnvironmentObject var player: RadioPlayer
    @AppStorage(RadioPlayer.rewindIntervalKey) private var rewindInterval = RadioPlayer.defaultRewindInterval
    /// Side of the square artwork this sits on — sizes and spacing scale from it, so it fits
    /// from the large channel artwork down to a 5-column mixtape tile.
    let edge: CGFloat
    let stopSize: CGFloat

    private var sideSize: CGFloat { max(10, min(14, edge * 0.15)) }
    private var spacing: CGFloat { max(1, edge * 0.1 - 4) }

    var body: some View {
        HStack(spacing: spacing) {
            // Not `.disabled`: a disabled button lets the click through to the artwork's
            // play/stop tap, which would stop the stream. It swallows the click instead.
            sideButton("gobackward", help: "Back \(rewindInterval) seconds") {
                if player.canRewind { player.rewind() }
            }
                .opacity(player.canRewind ? 1 : 0.4)
            Image(systemName: "stop.fill")
                .font(.system(size: stopSize, weight: .semibold))
        }
        .foregroundStyle(.white)
        .animation(.easeInOut(duration: 0.12), value: player.canRewind)
    }

    private func sideButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: sideSize, weight: .semibold))
                .frame(width: sideSize * 1.3, height: sideSize * 1.3)
                .contentShape(Rectangle())
        }
        .buttonStyle(SeekButtonStyle())
        .help(help)
        .accessibilityLabel(help)
    }

    /// "−1:05" style label for how far behind live the listener is.
    static func behindLabel(_ seconds: Int) -> String {
        String(format: "−%d:%02d", seconds / 60, seconds % 60)
    }
}

/// Plain, with a slight dim on press so the click registers.
private struct SeekButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
    }
}
