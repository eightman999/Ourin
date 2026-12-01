import Testing
@testable import Ourin

struct InvariantProofTests {
    @Test func anchorOperationsMatchEveryBytePair() throws {
        // Win32 R2_BLACK through R2_WHITE, in numeric ROP2 order. For
        // each operator its zero-based index is a four-bit truth table.
        let rops: [AnchorRasterOperation] = [
            .black, .notMergePen, .maskNotPen, .notCopyPen,
            .maskPenNot, .not, .xorPen, .notMaskPen,
            .maskPen, .notXorPen, .nop, .mergeNotPen,
            .copyPen, .mergePenNot, .mergePen, .white
        ]
        try #require(Set(rops + [.none]) == Set(AnchorRasterOperation.allCases))
        let tables = Array(rops.enumerated()) + [(offset: 0b1010, element: .none)]
        for (truthTable, operation) in tables {
            for source in 0...255 {
                for destination in 0...255 {
                    var expected: UInt8 = 0
                    for bit in 0..<8 {
                        let sourceBit = (source >> bit) & 1
                        let destinationBit = (destination >> bit) & 1
                        let row = 2 * sourceBit + destinationBit
                        if (truthTable >> row) & 1 == 1 {
                            expected |= 1 << bit
                        }
                    }
                    let actual = operation.apply(source: UInt8(source), destination: UInt8(destination))
                    guard actual == expected else {
                        Issue.record("\(operation)(\(source), \(destination)) returned \(actual), expected \(expected)")
                        return
                    }
                }
            }
        }
    }

    @Test func rejectedScheduleRowsUsePhysicalLineNumbers() {
        let valid = "event\t2026\t12\t1\t\t\t\t\t予定\t\t"
        for newline in ["\n", "\r\n", "\r"] {
            for leading in 0...4 {
                for middle in 0...4 {
                    var rows = Array(repeating: "", count: leading)
                    rows += ["# comment", "invalid", valid]
                    rows += Array(repeating: "", count: middle)
                    rows += ["invalid", ""]
                    let parsed = CalendarScheduleParser.parse(text: rows.joined(separator: newline))
                    #expect(parsed.rejectedLineNumbers == [leading + 2, leading + middle + 4])
                    #expect(parsed.schedules.map(\.caption) == ["予定"])
                }
            }
        }
    }

    @Test func namedReferencesAndAnUnusedRawSlotCoexistForEveryEvent() {
        for spec in EventReferenceTable.allSpecs {
            let extra = "Reference\(spec.references.count)"
            var input = [extra: "extra"]
            var expected = input
            for (index, label) in spec.references.enumerated() {
                let value = "\(spec.id)/\(label)"
                input[label] = value
                expected["Reference\(index)"] = value
            }
            #expect(EventReferenceTable.params(forEvent: spec.id, refs: input) == expected)
        }
    }

    @MainActor
    @Test func playbackQueueMatchesArrayAcrossOperationSequences() {
        func character(_ unit: GhostManager.PlaybackUnit?) -> Character? {
            guard case .text(let value) = unit else { return nil }
            return value
        }

        let operationCount = 7
        for sequence in 0..<(operationCount * operationCount * operationCount * operationCount) {
            var operations = sequence
            var queue = GhostManager.PlaybackQueue()
            var expected: [Character] = []
            for _ in 0..<4 {
                switch operations % operationCount {
                case 0:
                    queue.append(.text("甲"))
                    expected.append("甲")
                case 1:
                    queue.prepend(.text("乙"))
                    expected.insert("乙", at: 0)
                case 2:
                    let next = character(queue.popFirst())
                    let expectedNext = expected.isEmpty ? nil : expected.removeFirst()
                    #expect(next == expectedNext)
                case 3:
                    let priorCount = expected.count
                    queue.append(.text("丙"))
                    queue.append(.text("丁"))
                    queue.prioritizeAppendedUnits(after: priorCount)
                    expected.insert(contentsOf: ["丙", "丁"], at: 0)
                case 4:
                    queue.removeAll()
                    expected.removeAll()
                case 5:
                    var following = GhostManager.PlaybackQueue()
                    following.append(.text("戊"))
                    following.prepend(.text("己"))
                    queue.append(contentsOf: following)
                    expected.append(contentsOf: ["己", "戊"])
                default:
                    let characters: [Character] = ["庚", "辛"]
                    queue.prependCharacters(characters[...])
                    expected.insert(contentsOf: characters, at: 0)
                }
                #expect(queue.map { character($0) } == expected.map(Optional.some))
                operations /= operationCount
            }
        }
    }
}
