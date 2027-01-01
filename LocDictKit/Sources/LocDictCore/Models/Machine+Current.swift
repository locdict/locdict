import Darwin
import Foundation

extension Machine {
    /// This Mac: its memory in whole gigabytes and the generation of its chip.
    public static func current() -> Machine {
        let gigabyte: UInt64 = 1_073_741_824
        let memoryGB = Int((ProcessInfo.processInfo.physicalMemory + gigabyte / 2) / gigabyte)
        return Machine(memoryGB: memoryGB, chipGeneration: chipGeneration(fromProcessorName: processorName()))
    }

    private static func processorName() -> String {
        let key = "machdep.cpu.brand_string"
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(key, &buffer, &size, nil, 0) == 0 else { return "" }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }
}
