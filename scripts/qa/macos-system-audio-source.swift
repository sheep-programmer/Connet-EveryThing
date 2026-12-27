// Test-only independent playback source. Launch the built .app through
// LaunchServices so it has its own audio application identity.
import AppKit
import AVFoundation

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let path = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : Bundle.main.path(forResource: "test-tone", ofType: "wav")!
let source = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
source.volume = 0.25
source.numberOfLoops = -1
guard source.prepareToPlay(), source.play() else { exit(2) }
print("CET independent app audio playing")
fflush(stdout)
DispatchQueue.main.asyncAfter(deadline: .now() + 25) { app.terminate(nil) }
app.run()
