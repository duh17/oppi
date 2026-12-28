import WebKit

/// Which frame of a web view has text selected, for a page whose parts are frames of other origins: asked about
/// itself, the main frame knows nothing of a selection in one of those.
///
/// A script in every frame tells the app that something is selected there, never what: the text is read from that
/// frame once the person asks for a comment. It runs in a content world of its own, so the page's script can neither
/// see it nor speak for it. What is selected in a text field is not told.
final class WebFrameSelection: NSObject, WKScriptMessageHandler {
    static let world = WKContentWorld.world(name: "oppi.frame-selection")
    private static let handler = "oppiFrameSelection"

    /// The frame the person last selected text in, while it is selected.
    private(set) var frame: WKFrameInfo?
    private var document: Double?

    init(in controller: WKUserContentController) {
        super.init()
        controller.add(self, contentWorld: Self.world, name: Self.handler)
        controller.addUserScript(WKUserScript(
            source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Self.world
        ))
    }

    /// `id` tells the documents apart: one that loses its selection after another got one ends only its own. A
    /// field that is typed in ends any.
    private static let script = """
    (() => {
      const id = Math.random();
      addEventListener("selectionchange", () => {
        const selection = getSelection(), at = document.activeElement, node = selection?.anchorNode;
        const isEdited = (node?.nodeType === Node.ELEMENT_NODE ? node : node?.parentElement)?.isContentEditable === true;
        const isSelected = !!selection && !selection.isCollapsed && !isEdited;
        const isTyping = isEdited || (!isSelected && !!at?.matches("input, textarea"));
        webkit.messageHandlers.\(handler).postMessage([id, isSelected, isTyping]);
      }, true);
    })();
    """

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let said = message.body as? [NSNumber], said.count == 3 else { return }
        if said[1].boolValue {
            (frame, document) = (message.frameInfo, said[0].doubleValue)
        } else if said[2].boolValue || said[0].doubleValue == document {
            (frame, document) = (nil, nil)
        }
    }
}
