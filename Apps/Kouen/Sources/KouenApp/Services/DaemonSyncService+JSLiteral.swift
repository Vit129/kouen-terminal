import Foundation

extension DaemonSyncService {
    /// A JS string literal (quotes included) for `value`. The JSON encoding escapes every control
    /// character (`\r`, `\t`, ...), which hand-rolled backslash/quote/newline replacement missed.
    static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value), let literal = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return literal
    }

    static func interactScript(action: String, elementID: String, text: String?) -> String? {
        let elementIDLiteral = jsStringLiteral(elementID)
        let body: String
        switch action.lowercased() {
        case "type":
            let textLiteral = jsStringLiteral(text ?? "")
            body = """
            el.focus();
            el.value = \(textLiteral);
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
            return JSON.stringify({ok:true});
            """
        case "click":
            body = """
            el.click();
            return JSON.stringify({ok:true});
            """
        case "scroll":
            body = """
            el.scrollIntoView({ behavior: 'smooth', block: 'center' });
            return JSON.stringify({ok:true});
            """
        default:
            return nil
        }
        return """
        (function(){
          var id=\(elementIDLiteral);
          var el=Array.prototype.find.call(document.querySelectorAll('[data-kouen-ref]'),function(n){return n.getAttribute('data-kouen-ref')===id;});
          if(!el) return JSON.stringify({ok:false,error:'element not found'});
          \(body)
        })()
        """
    }
}
