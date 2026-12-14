import Foundation

/// 偽春菜の `shiori.dll`（32 ビット PE）を「読むだけ」の最小実装。
/// 実行もエミュレートもしない。文型の取り出し（`NiseHarunaSentenceProgram`）が使う。
struct NiseHarunaPEImage {
    private struct Section {
        var rva: UInt32
        var virtualSize: UInt32
        var rawOffset: UInt32
        var rawSize: UInt32
    }

    let bytes: [UInt8]
    let imageBase: UInt32
    private let sections: [Section]

    init?(data: Data) {
        let bytes = [UInt8](data)
        func u16(_ offset: Int) -> Int? {
            guard offset >= 0, offset + 2 <= bytes.count else { return nil }
            return Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
        }
        func u32(_ offset: Int) -> UInt32? {
            guard offset >= 0, offset + 4 <= bytes.count else { return nil }
            return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
        }
        guard bytes.count > 0x40, bytes[0] == 0x4D, bytes[1] == 0x5A,
              let header = u32(0x3C).map(Int.init),
              u32(header) == 0x0000_4550,
              let sectionCount = u16(header + 6),
              let optionalSize = u16(header + 20),
              u16(header + 24) == 0x10B,
              let imageBase = u32(header + 24 + 28) else { return nil }
        var sections: [Section] = []
        var offset = header + 24 + optionalSize
        for _ in 0..<sectionCount {
            guard let virtualSize = u32(offset + 8), let rva = u32(offset + 12),
                  let rawSize = u32(offset + 16), let rawOffset = u32(offset + 20) else { return nil }
            sections.append(Section(rva: rva, virtualSize: virtualSize, rawOffset: rawOffset, rawSize: rawSize))
            offset += 40
        }
        self.bytes = bytes
        self.imageBase = imageBase
        self.sections = sections
    }

    /// 仮想アドレスをファイル内の位置へ直す。ファイルに実体のない領域は `nil`。
    func offset(of address: UInt32) -> Int? {
        guard address >= imageBase else { return nil }
        let rva = address - imageBase
        for section in sections where rva >= section.rva {
            let delta = rva - section.rva
            guard delta < max(section.virtualSize, section.rawSize) else { continue }
            guard delta < section.rawSize else { return nil }
            let position = Int(section.rawOffset) + Int(delta)
            return position < bytes.count ? position : nil
        }
        return nil
    }

    func byte(at address: UInt32) -> UInt8? {
        offset(of: address).map { bytes[$0] }
    }

    func u32(at address: UInt32) -> UInt32? {
        guard let position = offset(of: address), position + 4 <= bytes.count else { return nil }
        return UInt32(bytes[position]) | UInt32(bytes[position + 1]) << 8
            | UInt32(bytes[position + 2]) << 16 | UInt32(bytes[position + 3]) << 24
    }

    /// Delphi の文字列定数（参照数 -1、長さ、本体、NUL）。該当しなければ `nil`。
    func longString(at address: UInt32) -> [UInt8]? {
        guard let position = offset(of: address), position >= 8 else { return nil }
        func i32(_ at: Int) -> Int32 {
            Int32(bitPattern: UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8
                | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24)
        }
        let length = Int(i32(position - 4))
        guard i32(position - 8) == -1, length >= 0, length < 4000,
              position + length < bytes.count, bytes[position + length] == 0 else { return nil }
        return Array(bytes[position..<position + length])
    }
}

/// x86（32 ビット）命令 1 つ。文型の取り出しに要る形だけを区別し、それ以外は `unk` とする。
struct NiseHarunaX86Instruction {
    struct Memory: Equatable {
        var base: String?
        var index: String?
        var scale = 1
        var displacement = 0
        var isByte = false
    }

    enum Operand: Equatable {
        case register(String)
        case immediate(Int)
        case memory(Memory)
    }

    var address: UInt32
    var length: Int
    var mnemonic: String
    var operands: [Operand] = []
    /// `fs:` 付き（例外フレームの操作）。
    var usesFS = false

    /// 直接の飛び先（`jmp`・`jcc`・`call` の相対形）。
    var directTarget: Int? {
        guard operands.count == 1, case .immediate(let target) = operands[0] else { return nil }
        return target
    }
}

/// Delphi が出す範囲の命令だけを扱う小さな逆アセンブラ。
/// 知らない命令は長さ 1 の `unk` として返す（呼び出し側が「未対応」と判断する）。
enum NiseHarunaX86Decoder {
    private static let reg32 = ["eax", "ecx", "edx", "ebx", "esp", "ebp", "esi", "edi"]
    private static let reg8 = ["al", "cl", "dl", "bl", "ah", "ch", "dh", "bh"]
    private static let arithmetic = ["add", "or", "adc", "sbb", "and", "sub", "xor", "cmp"]
    private static let shifts = ["rol", "ror", "rcl", "rcr", "shl", "shr", "sal", "sar"]
    private static let conditions = ["jo", "jno", "jb", "jae", "je", "jne", "jbe", "ja",
                                     "js", "jns", "jp", "jnp", "jl", "jge", "jle", "jg"]

    static func decode(_ image: NiseHarunaPEImage, at address: UInt32) -> NiseHarunaX86Instruction {
        var reader = Reader(image: image, address: address)
        var instruction = NiseHarunaX86Instruction(address: address, length: 1, mnemonic: "unk")
        var unsupportedPrefix = false
        var operand16 = false

        var opcode = reader.u8()
        prefixes: while let value = opcode {
            switch value {
            case 0x64: instruction.usesFS = true
            case 0x26, 0x2E, 0x36, 0x3E, 0x65: break
            case 0x66: operand16 = true; unsupportedPrefix = true
            case 0x67, 0xF0, 0xF2, 0xF3: unsupportedPrefix = true
            default: break prefixes
            }
            opcode = reader.u8()
        }
        guard let op = opcode else { return instruction }

        func immediate32() -> Int? { operand16 ? reader.i16() : reader.i32() }
        var mnemonic = "unk"
        var operands: [NiseHarunaX86Instruction.Operand] = []
        var valid = true

        switch op {
        case 0x00...0x3F where op & 7 < 6:
            let name = arithmetic[Int(op >> 3)]
            switch op & 7 {
            case 0, 1, 2, 3:
                let isByte = op & 1 == 0
                guard let (reg, rm) = reader.modRM(isByte: isByte) else { valid = false; break }
                let register = NiseHarunaX86Instruction.Operand.register((isByte ? reg8 : reg32)[reg])
                operands = op & 2 == 0 ? [rm, register] : [register, rm]
            case 4:
                guard let value = reader.i8() else { valid = false; break }
                operands = [.register("al"), .immediate(value)]
            default:
                guard let value = immediate32() else { valid = false; break }
                operands = [.register("eax"), .immediate(value)]
            }
            mnemonic = name
        case 0x0F:
            guard let second = reader.u8() else { valid = false; break }
            switch second {
            case 0x80...0x8F:
                guard let relative = reader.i32() else { valid = false; break }
                mnemonic = conditions[Int(second & 0x0F)]
                operands = [.immediate(reader.target(relative))]
            case 0x90...0x9F, 0xAF, 0xB6, 0xB7, 0xBE, 0xBF:
                valid = reader.modRM(isByte: false) != nil
            default:
                break
            }
        case 0x40...0x47: mnemonic = "inc"; operands = [.register(reg32[Int(op & 7)])]
        case 0x48...0x4F: mnemonic = "dec"; operands = [.register(reg32[Int(op & 7)])]
        case 0x50...0x57: mnemonic = "push"; operands = [.register(reg32[Int(op & 7)])]
        case 0x58...0x5F: mnemonic = "pop"; operands = [.register(reg32[Int(op & 7)])]
        case 0x68:
            guard let value = immediate32() else { valid = false; break }
            mnemonic = "push"; operands = [.immediate(value)]
        case 0x6A:
            guard let value = reader.i8() else { valid = false; break }
            mnemonic = "push"; operands = [.immediate(value)]
        case 0x69, 0x6B:
            guard let (reg, rm) = reader.modRM(isByte: false),
                  let value = op == 0x69 ? immediate32() : reader.i8() else { valid = false; break }
            mnemonic = "imul"; operands = [.register(reg32[reg]), rm, .immediate(value)]
        case 0x70...0x7F:
            guard let relative = reader.i8() else { valid = false; break }
            mnemonic = conditions[Int(op & 0x0F)]
            operands = [.immediate(reader.target(relative))]
        case 0x80, 0x81, 0x82, 0x83:
            let isByte = op == 0x80 || op == 0x82
            guard let (reg, rm) = reader.modRM(isByte: isByte),
                  let value = op == 0x81 ? immediate32() : reader.i8() else { valid = false; break }
            mnemonic = arithmetic[reg]; operands = [rm, .immediate(value)]
        case 0x84, 0x85:
            let isByte = op == 0x84
            guard let (reg, rm) = reader.modRM(isByte: isByte) else { valid = false; break }
            mnemonic = "test"; operands = [rm, .register((isByte ? reg8 : reg32)[reg])]
        case 0x86, 0x87:
            valid = reader.modRM(isByte: op == 0x86) != nil
        case 0x88, 0x89, 0x8A, 0x8B:
            let isByte = op & 1 == 0
            guard let (reg, rm) = reader.modRM(isByte: isByte) else { valid = false; break }
            let register = NiseHarunaX86Instruction.Operand.register((isByte ? reg8 : reg32)[reg])
            mnemonic = "mov"; operands = op & 2 == 0 ? [rm, register] : [register, rm]
        case 0x8D:
            guard let (reg, rm) = reader.modRM(isByte: false) else { valid = false; break }
            mnemonic = "lea"; operands = [.register(reg32[reg]), rm]
        case 0x8F:
            guard let (_, rm) = reader.modRM(isByte: false) else { valid = false; break }
            mnemonic = "pop"; operands = [rm]
        case 0x90: mnemonic = "nop"
        case 0xA0, 0xA1, 0xA2, 0xA3:
            guard let value = reader.i32() else { valid = false; break }
            let isByte = op & 1 == 0
            let memory = NiseHarunaX86Instruction.Operand.memory(
                .init(displacement: Int(UInt32(bitPattern: Int32(value))), isByte: isByte))
            let register = NiseHarunaX86Instruction.Operand.register(isByte ? "al" : "eax")
            mnemonic = "mov"; operands = op & 2 == 0 ? [register, memory] : [memory, register]
        case 0xA8:
            guard let value = reader.i8() else { valid = false; break }
            mnemonic = "test"; operands = [.register("al"), .immediate(value)]
        case 0xA9:
            guard let value = immediate32() else { valid = false; break }
            mnemonic = "test"; operands = [.register("eax"), .immediate(value)]
        case 0xB0...0xB7:
            guard let value = reader.i8() else { valid = false; break }
            mnemonic = "mov"; operands = [.register(reg8[Int(op & 7)]), .immediate(value)]
        case 0xB8...0xBF:
            guard let value = immediate32() else { valid = false; break }
            mnemonic = "mov"; operands = [.register(reg32[Int(op & 7)]), .immediate(value)]
        case 0xC0, 0xC1:
            guard let (reg, rm) = reader.modRM(isByte: op == 0xC0), let value = reader.i8() else {
                valid = false; break
            }
            mnemonic = shifts[reg]; operands = [rm, .immediate(value)]
        case 0xD0, 0xD1:
            guard let (reg, rm) = reader.modRM(isByte: op == 0xD0) else { valid = false; break }
            mnemonic = shifts[reg]; operands = [rm, .immediate(1)]
        case 0xD2, 0xD3:
            guard let (reg, rm) = reader.modRM(isByte: op == 0xD2) else { valid = false; break }
            mnemonic = shifts[reg]; operands = [rm, .register("cl")]
        case 0xD8...0xDF:
            valid = reader.modRM(isByte: false) != nil
        case 0xC2:
            valid = reader.i16() != nil
            mnemonic = "ret"
        case 0xC3: mnemonic = "ret"
        case 0xC6, 0xC7:
            let isByte = op == 0xC6
            guard let (reg, rm) = reader.modRM(isByte: isByte),
                  let value = isByte ? reader.i8() : immediate32() else { valid = false; break }
            if reg == 0 { mnemonic = "mov"; operands = [rm, .immediate(value)] }
        case 0xE8, 0xE9:
            guard let relative = reader.i32() else { valid = false; break }
            mnemonic = op == 0xE8 ? "call" : "jmp"
            operands = [.immediate(reader.target(relative))]
        case 0xEB:
            guard let relative = reader.i8() else { valid = false; break }
            mnemonic = "jmp"; operands = [.immediate(reader.target(relative))]
        case 0xF6, 0xF7:
            let isByte = op == 0xF6
            guard let (reg, rm) = reader.modRM(isByte: isByte) else { valid = false; break }
            if reg < 2 {
                guard let value = isByte ? reader.i8() : immediate32() else { valid = false; break }
                mnemonic = "test"; operands = [rm, .immediate(value)]
            }
        case 0xFE, 0xFF:
            guard let (reg, rm) = reader.modRM(isByte: op == 0xFE) else { valid = false; break }
            switch (op, reg) {
            case (_, 0): mnemonic = "inc"; operands = [rm]
            case (_, 1): mnemonic = "dec"; operands = [rm]
            case (0xFF, 2): mnemonic = "call"; operands = [rm]
            case (0xFF, 4): mnemonic = "jmp"; operands = [rm]
            case (0xFF, 6): mnemonic = "push"; operands = [rm]
            default: break
            }
        default:
            break
        }

        guard valid else { return instruction }
        instruction.length = reader.consumed
        instruction.mnemonic = unsupportedPrefix ? "unk" : mnemonic
        instruction.operands = unsupportedPrefix ? [] : operands
        return instruction
    }

    private struct Reader {
        let image: NiseHarunaPEImage
        let start: UInt32
        private(set) var consumed = 0

        init(image: NiseHarunaPEImage, address: UInt32) {
            self.image = image
            self.start = address
        }

        mutating func u8() -> UInt8? {
            guard let value = image.byte(at: start &+ UInt32(consumed)) else { return nil }
            consumed += 1
            return value
        }

        mutating func i8() -> Int? {
            u8().map { Int(Int8(bitPattern: $0)) }
        }

        mutating func i16() -> Int? {
            guard let low = u8(), let high = u8() else { return nil }
            return Int(Int16(bitPattern: UInt16(low) | UInt16(high) << 8))
        }

        mutating func i32() -> Int? {
            guard let value = image.u32(at: start &+ UInt32(consumed)) else { return nil }
            consumed += 4
            return Int(Int32(bitPattern: value))
        }

        /// 命令の末尾（＝今の読み取り位置）からの相対で飛び先を求める。
        func target(_ relative: Int) -> Int {
            Int(UInt32(truncatingIfNeeded: Int(start) + consumed + relative))
        }

        mutating func modRM(isByte: Bool) -> (Int, NiseHarunaX86Instruction.Operand)? {
            guard let value = u8() else { return nil }
            let mod = Int(value >> 6), reg = Int(value >> 3 & 7), rm = Int(value & 7)
            if mod == 3 {
                return (reg, .register((isByte ? reg8 : reg32)[rm]))
            }
            var memory = NiseHarunaX86Instruction.Memory(isByte: isByte)
            var absolute = false
            if rm == 4 {
                guard let sib = u8() else { return nil }
                let index = Int(sib >> 3 & 7), base = Int(sib & 7)
                if index != 4 {
                    memory.index = reg32[index]
                    memory.scale = 1 << Int(sib >> 6)
                }
                if base == 5, mod == 0 { absolute = true } else { memory.base = reg32[base] }
            } else if rm == 5, mod == 0 {
                absolute = true
            } else {
                memory.base = reg32[rm]
            }
            if absolute {
                guard let displacement = i32() else { return nil }
                memory.displacement = memory.index == nil
                    ? Int(UInt32(bitPattern: Int32(displacement))) : displacement
            } else if mod == 1 {
                guard let displacement = i8() else { return nil }
                memory.displacement = displacement
            } else if mod == 2 {
                guard let displacement = i32() else { return nil }
                memory.displacement = displacement
            }
            return (reg, .memory(memory))
        }
    }
}
