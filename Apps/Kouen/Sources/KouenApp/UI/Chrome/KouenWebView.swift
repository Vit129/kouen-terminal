import AppKit
import WebKit

/// The WKWebView every Kouen pane creates.
///
/// It opts out of the Touch Bar. On macOS 27.2 (WebKit 22625) a selection change in an editable
/// field made WebKit build its text Touch Bar, and `WebCore::localizedString` dereferenced a null
/// bundle inside `-[WKTextListTouchBarViewController initWithWebViewImpl:]`, crashing the app on
/// Macs with a Touch Bar. WebKit only builds Touch Bars after its own `makeTouchBar` ran once,
/// so returning nil here without calling super keeps that path from ever running.
final class KouenWebView: WKWebView {
    override func makeTouchBar() -> NSTouchBar? { nil }
}
