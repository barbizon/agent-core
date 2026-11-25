import SwiftUI
import WebKit

/// Mermaid diagrams drawn as pictures (boxes and arrows) in docs and service maps.
/// Mermaid itself (mermaid.min.js, pinned) ships inside the app, so drawing works offline;
/// the page loads nothing from the network.
enum Mermaid {
    /// The bundled script: in Orwick.app's Resources, or next to the sources (swift run, tests).
    static let script: String? = {
        let candidates = [
            Bundle.main.url(forResource: "mermaid.min", withExtension: "js"),
            URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../Resources/mermaid.min.js").standardizedFileURL,
        ]
        for case let url? in candidates {
            if let text = try? String(contentsOf: url, encoding: .utf8) { return text }
        }
        return nil
    }()

    /// The page that draws one diagram and reports its height (or the error) back.
    static func page(_ source: String, dark: Bool) -> String {
        let escaped = source
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:">
        <style>
          html, body { margin: 0; padding: 0; background: transparent; }
          body { font: 13px -apple-system, sans-serif; color: \(dark ? "#ddd" : "#222"); }
          #d { padding: 8px 4px; overflow-x: auto; cursor: grab; }
          #d svg { height: auto; display: block; margin: 0 auto; }
          pre { white-space: pre-wrap; color: #c33; }
        </style></head><body>
        <div id="d" class="mermaid">\(escaped)</div>
        <script>\(script ?? "")</script>
        <script>
          // The picture's size. Small diagrams are drawn as they are. A big one is shrunk to
          // the window, but not below 75%: past that its text is too small, so it scrolls
          // sideways instead. setZoom(0) fits the width, setZoom(1.5) is 150%.
          const box = document.getElementById('d');
          let zoom = null, natural = 0, scale = 1;
          function resize() {
            const svg = box.querySelector('svg');
            if (!svg) return;
            natural = natural || svg.viewBox.baseVal.width || svg.getBoundingClientRect().width;
            const fit = Math.min(1, (box.clientWidth - 8) / natural);
            scale = zoom === null ? Math.max(fit, 0.75) : zoom === 0 ? fit : zoom;
            svg.style.maxWidth = 'none';
            svg.style.width = Math.round(natural * scale) + 'px';
          }
          function report() {
            resize();
            const h = Math.ceil(box.getBoundingClientRect().height);
            window.webkit.messageHandlers.size.postMessage({ height: h, scale: scale });
          }
          function setZoom(value) { zoom = value; report(); }
          // Drag the picture sideways (a mouse has no sideways wheel).
          let dragFrom = null;
          box.addEventListener('mousedown', e => { dragFrom = e.clientX + box.scrollLeft; });
          window.addEventListener('mousemove', e => { if (dragFrom !== null) box.scrollLeft = dragFrom - e.clientX; });
          window.addEventListener('mouseup', () => { dragFrom = null; });
          if (!window.mermaid) {
            box.innerHTML = '<pre>The diagram drawer is missing from this build.</pre>';
            report();
          } else {
            mermaid.initialize({ startOnLoad: false, securityLevel: 'strict',
                                 theme: '\(dark ? "dark" : "default")', flowchart: { useMaxWidth: true },
                                 sequence: { useMaxWidth: true } });
            mermaid.run({ querySelector: '#d' })
              .catch(e => { box.innerHTML =
                             '<pre>Diagram error: ' + String(e.message || e).replace(/</g, '&lt;') + '</pre>'; })
              .finally(() => { report(); new ResizeObserver(report).observe(document.body); });
          }
        </script></body></html>
        """
    }
}

/// One drawn diagram; its height follows the picture. "Source" shows the Mermaid text.
struct MermaidView: View {
    let source: String
    let tint: Color
    @State private var height: CGFloat = 80
    @State private var scale: CGFloat = 1     // how big the picture is drawn now, as the page reports it
    @State private var zoom: CGFloat? = nil   // nil = the page chooses; 0 = fit the width; else the scale
    @State private var showSource = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("Diagram", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                Spacer()
                if !showSource {
                    Button { zoom = max(0.25, ((scale - 0.25) * 4).rounded(.up) / 4) } label: { Image(systemName: "minus.magnifyingglass") }
                        .help("Smaller")
                    Text("\(Int((scale * 100).rounded()))%")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Button { zoom = min(3, ((scale + 0.25) * 4).rounded(.down) / 4) } label: { Image(systemName: "plus.magnifyingglass") }
                        .help("Bigger")
                    Button("Fit") { zoom = 0 }
                        .help("Fit the whole diagram into the window's width")
                }
                Button(showSource ? "Picture" : "Source") { showSource.toggle() }
            }
            .buttonStyle(.borderless)
            .font(.caption)
            if showSource {
                Text(source)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            } else {
                DiagramWebView(html: Mermaid.page(source, dark: colorScheme == .dark), zoom: zoom, height: $height, scale: $scale)
                    .frame(height: height)
                    .frame(maxWidth: .infinity)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

/// The picture is as tall as its diagram, so it never scrolls up or down by itself. A web
/// view keeps scroll events to itself all the same; this one hands them to the doc or map
/// around it, so a diagram that fills the window doesn't stop you from scrolling past it.
/// Sideways scrolling moves the picture inside its own frame (a wide diagram).
private final class DiagramPicture: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) {
            let step = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.scrollingDeltaX * 10
            evaluateJavaScript("box.scrollLeft -= \(step)")
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }
}

private struct DiagramWebView: NSViewRepresentable {
    let html: String
    let zoom: CGFloat?
    @Binding var height: CGFloat
    @Binding var scale: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(height: $height, scale: $scale) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "size")
        config.websiteDataStore = .nonPersistent()
        let view = DiagramPicture(frame: .zero, configuration: config)
        view.setValue(false, forKey: "drawsBackground")   // the doc's background shows through
        view.navigationDelegate = context.coordinator
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        if context.coordinator.loaded != html {
            context.coordinator.loaded = html
            context.coordinator.zoom = nil   // a new picture starts at the size the page chooses
            view.loadHTMLString(html, baseURL: nil)
        }
        if let zoom, context.coordinator.zoom != zoom {
            context.coordinator.zoom = zoom
            view.evaluateJavaScript("setZoom(\(zoom))")
        }
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "size")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var height: Binding<CGFloat>
        var scale: Binding<CGFloat>
        var loaded: String?
        var zoom: CGFloat?

        init(height: Binding<CGFloat>, scale: Binding<CGFloat>) {
            self.height = height
            self.scale = scale
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let value = (body["height"] as? NSNumber)?.doubleValue,
                  value > 0 else { return }
            let next = CGFloat(min(value + 4, 12000))
            if abs(next - height.wrappedValue) > 1 { height.wrappedValue = next }
            if let shown = (body["scale"] as? NSNumber)?.doubleValue, abs(shown - scale.wrappedValue) > 0.005 {
                scale.wrappedValue = shown
            }
        }

        /// Links in a diagram never open inside the app.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.navigationType == .other ? .allow : .cancel)
        }
    }
}
