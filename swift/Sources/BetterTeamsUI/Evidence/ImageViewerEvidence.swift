// ImageViewerEvidence.swift — IMGWIN: `<route>?viewer=landscape|portrait`
// opens the image viewer on a demo fixture and captures it instead of the
// main window (window sizing + theme evidence). Demo/evidence only.
import AppKit
import OstMacCore

@MainActor
enum ImageViewerEvidence {
    private static var opened = false

    /// Open the requested viewer once (called from `settle`, never from
    /// `ready`). Resets the reuse flag when no viewer is asked for, so a
    /// reused harness opens it again on the next run. The open is passive
    /// (message.md §10): ordered front without activating or taking key.
    static func prepare(_ wc: ShellWindowController, route: String?) {
        guard wc.model.options.evidence,
              let kind = route.flatMap(Route.init(string:))?.query["viewer"] else {
            opened = false
            return
        }
        guard !opened else { return }
        opened = true
        let viewer = ImageViewerController.shared
        let portrait = kind == "portrait"
        let item = ImageViewerItem(url: portrait ? DemoMedia.photo3 : DemoMedia.photo1,
                                   messageID: "evidence", alt: portrait ? "Portrait" : "Landscape")
        viewer.show(nav: ImageViewerNav(items: [item], current: item), thumbs: Self.demoThumb, demo: true,
                    saver: { _, _, _, _, _ in }, passive: true)
        CallEvidence.focus(viewer.window, over: wc)
    }

    /// True when no viewer was asked for, or once it shows the full
    /// image. Side-effect free: opening happens in `prepare`.
    static func ready(_ wc: ShellWindowController, route: String?) -> Bool {
        guard wc.model.options.evidence,
              route.flatMap(Route.init(string:))?.query["viewer"] != nil else { return true }
        guard opened else { return false }
        return ImageViewerController.shared.evidenceLoaded
    }

    /// The bubble's thumbnail decode, as a timeline click supplies it.
    private static func demoThumb(_ item: ImageViewerItem) -> NSImage? {
        (try? DemoMedia.data(for: item.url)).flatMap(NSImage.init(data:))
    }
}
