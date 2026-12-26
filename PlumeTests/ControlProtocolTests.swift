import CoreGraphics
import Foundation
import Testing

@testable import Plume

/// The control server's NDJSON vocabulary decodes every command from its
/// flat request shape and encodes results and errors the client can key on.
struct ControlProtocolTests {
    private func decode(_ json: String) throws -> ControlServerRequest {
        try JSONDecoder().decode(ControlServerRequest.self, from: Data(json.utf8))
    }

    @Test func listDecodesItsFilterWithoutEatingTheRequestID() throws {
        let request = try decode(#"{"id":"7","command":"list","plumeID":"task-row","label":"Fix"}"#)
        #expect(request.id == "7")
        guard case .list(let params) = request.command else { Issue.record("not list"); return }
        #expect(params.plumeID == "task-row")
        #expect(params.label == "Fix")
        #expect(params.windowNumber == nil)
    }

    @Test func targetDecodesBothForms() throws {
        let control = try decode(#"{"id":"1","command":"describe","target":{"id":"tab-chip","index":2}}"#)
        guard case .describe(let target) = control.command else { Issue.record("not describe"); return }
        #expect(target == .control(id: "tab-chip", index: 2, label: nil))

        let surface = try decode(#"{"id":"2","command":"readText","target":{"kind":"composer"}}"#)
        guard case .readText(let kind) = surface.command else { Issue.record("not readText"); return }
        #expect(kind == .composer)
    }

    @Test func dragDecodesItsPayloadAndDestination() throws {
        let request = try decode(#"{"id":"9","command":"drag","text":"abc","target":{"id":"tab-chip","index":1}}"#)
        guard case .drag(let params) = request.command else { Issue.record("not drag"); return }
        #expect(params.text == "abc")
        #expect(params.files == nil)
        #expect(params.target == .control(id: "tab-chip", index: 1, label: nil))
    }

    @Test func everyCommandDecodes() throws {
        let lines = [
            #"{"id":"a","command":"invoke","target":{"id":"x"}}"#,
            #"{"id":"b","command":"setValue","target":{"kind":"composer"},"value":"hi"}"#,
            #"{"id":"c","command":"clickSpan","matching":"world"}"#,
            #"{"id":"d","command":"click","x":10,"y":20}"#,
            #"{"id":"e","command":"screenshot"}"#,
            #"{"id":"f","command":"hierarchy","format":"json","textLimit":0}"#,
            #"{"id":"g","command":"hover","target":{"id":"task-row","index":1}}"#,
            #"{"id":"h","command":"clear","windowNumber":3}"#,
            #"{"id":"i","command":"drag","files":["/tmp"],"x":10,"y":20}"#,
        ]
        for line in lines {
            _ = try decode(line)
        }
        guard case .clickSpan(let span) = try decode(lines[2]).command else { Issue.record("not clickSpan"); return }
        #expect(span.occurrence == 0)
        guard case .click(let click) = try decode(lines[3]).command else { Issue.record("not click"); return }
        #expect(click.clickCount == 1)
        #expect(click.modifiers.isEmpty)
        guard case .click(let held) = try decode(#"{"id":"c","command":"click","x":1,"y":2,"modifiers":["command"]}"#).command else {
            Issue.record("not click"); return
        }
        #expect(held.modifiers == ["command"])
        guard case .hierarchy(let hierarchy) = try decode(lines[5]).command else { Issue.record("not hierarchy"); return }
        #expect(hierarchy.format == .json)
        #expect(hierarchy.textLimit == 0)
        guard case .hover(let hover) = try decode(lines[6]).command else { Issue.record("not hover"); return }
        #expect(hover.target == .control(id: "task-row", index: 1, label: nil) && hover.x == nil)
        guard case .clear(let clear) = try decode(lines[7]).command else { Issue.record("not clear"); return }
        #expect(clear.windowNumber == 3)
    }

    @Test func selectionCommandsDecode() throws {
        guard case .selection = try decode(#"{"id":"1","command":"selection"}"#).command else { Issue.record("not selection"); return }
        guard case .selectText(let one) = try decode(#"{"id":"2","command":"selectText","matching":"hi"}"#).command else {
            Issue.record("not selectText"); return
        }
        #expect(one == SelectTextParams(matching: "hi"))
        let span = try decode(#"{"id":"3","command":"selectText","from":"a","to":"b","occurrence":2}"#)
        guard case .selectText(let two) = span.command else { Issue.record("not selectText"); return }
        #expect(two == SelectTextParams(from: "a", to: "b", occurrence: 2))
    }

    @Test func unknownCommandsAndKindsAreRejected() {
        #expect(throws: DecodingError.self) { try decode(#"{"id":"1","command":"dance"}"#) }
        #expect(throws: DecodingError.self) { try decode(#"{"id":"1","command":"readText","target":{"kind":"menu"}}"#) }
    }

    @Test func responsesEncodeOKAndErrorShapes() throws {
        let ok = ControlServerResponse.success(id: "1", .text(TextResult(text: "hi", rows: nil))).encodedLine()
        let okJSON = try JSONSerialization.jsonObject(with: ok.dropLast()) as? [String: Any]
        #expect(okJSON?["ok"] as? Bool == true)
        #expect((okJSON?["result"] as? [String: Any])?["text"] as? String == "hi")
        #expect(ok.last == 0x0A)

        let failed = ControlServerResponse.failure(id: nil, "nope").encodedLine()
        let failedJSON = try JSONSerialization.jsonObject(with: failed.dropLast()) as? [String: Any]
        #expect(failedJSON?["ok"] as? Bool == false)
        #expect(failedJSON?["error"] as? String == "nope")
        #expect(failedJSON?["id"] == nil)
    }

    @Test func hierarchyNodesRoundTrip() throws {
        let node = HierarchyNode(
            kind: "NSTextField", plumeID: nil, index: nil, label: nil, value: nil, text: "hello",
            isEnabled: true, frame: Rect(CGRect(x: 1, y: 2, width: 3, height: 4)),
            children: [HierarchyNode(kind: "control", plumeID: "t", index: 0, frame: Rect(.zero))]
        )
        let data = try JSONEncoder().encode(node)
        #expect(try JSONDecoder().decode(HierarchyNode.self, from: data) == node)
    }

    @Test func markdownStateDecodesMaxLength() throws {
        guard case .markdownState(let params) = try decode(#"{"id":"1","command":"markdown.state","label":"a.md","maxLength":40}"#).command
        else { Issue.record("not markdown.state"); return }
        #expect(params == MarkdownTabParams(tabID: nil, label: "a.md", maxLength: 40))
    }

    @Test func markdownUndoAndRedoDecode() throws {
        guard case .undoMarkdown(let undo) = try decode(#"{"id":"1","command":"markdown.undo","label":"a.md"}"#).command
        else { Issue.record("not markdown.undo"); return }
        #expect(undo == MarkdownTabParams(tabID: nil, label: "a.md", maxLength: nil))
        guard case .redoMarkdown = try decode(#"{"id":"2","command":"markdown.redo"}"#).command
        else { Issue.record("not markdown.redo"); return }
    }

    @Test func fileZoomDecodesAPercentAndAFit() throws {
        guard case .zoomFile(let zoomed) = try decode(#"{"id":"1","command":"file.zoom","label":"a.png","percent":150}"#).command,
              case .zoomFile(let fitted) = try decode(#"{"id":"2","command":"file.zoom","animated":true}"#).command
        else { Issue.record("not file.zoom"); return }
        #expect(zoomed == FileZoomParams(label: "a.png", percent: 150))
        #expect(fitted == FileZoomParams(animated: true))
    }

    @Test func composerUndoAndRedoDecode() throws {
        guard case .undoComposer = try decode(#"{"id":"1","command":"composer.undo"}"#).command
        else { Issue.record("not composer.undo"); return }
        guard case .redoComposer = try decode(#"{"id":"2","command":"composer.redo"}"#).command
        else { Issue.record("not composer.redo"); return }
    }

    @Test func markdownAlertDecodesAReadAndAPress() throws {
        guard case .markdownAlert(let read) = try decode(#"{"id":"1","command":"markdown.alert"}"#).command
        else { Issue.record("not markdown.alert"); return }
        #expect(read.press == nil)
        guard case .markdownAlert(let press) = try decode(#"{"id":"2","command":"markdown.alert","press":"Don't Save"}"#).command
        else { Issue.record("not markdown.alert"); return }
        #expect(press.press == "Don't Save")
    }

    @Test func noShownAlertEncodesAsNull() throws {
        let line = ControlServerResponse.success(id: "1", .markdownAlert(MarkdownAlertResult())).encodedLine()
        let json = try JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any]
        let result = json?["result"] as? [String: Any]
        #expect(result?.keys.contains("alert") == true)
        #expect(result?["alert"] is NSNull)
        #expect(result?["pressed"] == nil)
    }
}
