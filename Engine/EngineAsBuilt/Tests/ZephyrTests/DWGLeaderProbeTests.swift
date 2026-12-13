import XCTest
import Foundation
@testable import ZephyrCore

/// TEMPORARY probe: isolate whether ODA rejects the LEADER record or
/// the annotation MTEXT written by DWGFileWriter's leader path.
final class DWGLeaderProbeTests: XCTestCase {

    @MainActor
    func testLeaderVariants() throws {
        func makeDoc(text: String, withLeader: Bool) -> CADDocument {
            let doc = CADDocument()
            let layer0 = Layer(name: "0")
            doc.importLayersBlocksEntities(layers: [layer0], blocks: [], entities: [])
            var entities: [CADEntity] = []
            if withLeader {
                let style = CADLeaderStyle(name: "Standard", textHeight: 2.5)
                let data = CADLeaderData(
                    styleName: "Standard",
                    branches: [CADLeaderBranch(vertices: [
                        Vector3(x: 0, y: 0, z: 0), Vector3(x: 5, y: -5, z: 0),
                        Vector3(x: 9, y: -5, z: 0)])],
                    contentType: text.isEmpty ? .none : .mtext, text: text,
                    contentPosition: Vector3(x: 9, y: -5, z: 0),
                    styleOverrides: style)
                let geometry = CADLeaderGeometry.build(
                    data: data, style: style, blockResolver: { _ in nil })
                entities.append(CADEntity(
                    layerID: layer0.handle, localGeometry: geometry,
                    leaderData: CADLeaderDataBox(data)))
            } else {
                entities.append(CADEntity(
                    layerID: layer0.handle,
                    localGeometry: [.text(
                        position: Vector3(x: 9, y: -5, z: 0), text: "NOTE",
                        height: 2.5, rotation: 0, style: "Standard",
                        alignH: 0, alignV: 0, mtextWidth: 10)]))
            }
            doc.importLayersBlocksEntities(layers: [], blocks: [], entities: entities)
            return doc
        }
        let variants: [(String, CADDocument)] = [
            ("leader-none", makeDoc(text: "", withLeader: true)),
            ("leader-text", makeDoc(text: "NOTE", withLeader: true)),
            ("mtext-only", makeDoc(text: "", withLeader: false)),
        ]
        for (label, doc) in variants {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("probe-\(label).dwg")
            try? FileManager.default.removeItem(at: url)
            try NativeDWGCodec.writeViews(
                [DrawingView(name: "Model", kind: .model, document: doc)], to: url)
        }
        let url15 = FileManager.default.temporaryDirectory
            .appendingPathComponent("probe-leader-text-ac1015.dwg")
        try? FileManager.default.removeItem(at: url15)
        try NativeDWGCodec.writeViews(
            [DrawingView(name: "Model", kind: .model,
                         document: makeDoc(text: "NOTE", withLeader: true))],
            to: url15, dxfVersion: .r2000)
    }
}
