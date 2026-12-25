import Foundation

/// The pixel loops of the Tight decoder. They write through pointers: with one
/// `Data.append` per byte a full screen took most of a tenth of a second.
/// The caller checks the input sizes.
enum TightPixels {
    /// 3 bytes R, G, B per pixel to B, G, R, 255.
    static func expandRGB(_ data: Data, pixelCount: Int) -> Data {
        filled(byteCount: pixelCount * 4) { output in
            data.withUnsafeBytes { source in
                precondition(source.count >= pixelCount * 3)
                let input = source.bindMemory(to: UInt8.self).baseAddress!
                for pixel in 0..<pixelCount {
                    let from = input + pixel * 3
                    let value = UInt32(from[2]) | UInt32(from[1]) << 8
                        | UInt32(from[0]) << 16 | 0xFF00_0000
                    output.storeBytes(of: value.littleEndian, toByteOffset: pixel * 4, as: UInt32.self)
                }
            }
        }
    }

    /// One bit per pixel (each row starts on a new byte) with 2 colors, else
    /// one byte per pixel. An index past the palette takes the last color.
    static func expandPalette(
        _ indices: Data, palette: [Data], width: Int, height: Int, bytesPerPixel: Int
    ) -> Data {
        bytesPerPixel == 4
            ? expand(indices, colors: palette.map { word($0, as: UInt32.self) }, width: width, height: height)
            : expand(indices, colors: palette.map { word($0, as: UInt16.self) }, width: width, height: height)
    }

    /// The gradient filter: each byte is the difference to left + up - up-left,
    /// limited to 0...255 (libvncclient, tight.c, FilterGradient24).
    static func decodeGradient(_ residuals: Data, width: Int, height: Int) -> Data {
        filled(byteCount: width * height * 4) { output in
            residuals.withUnsafeBytes { source in
                precondition(source.count >= width * height * 3)
                let input = source.bindMemory(to: UInt8.self).baseAddress!
                let pixels = output.bindMemory(to: UInt8.self).baseAddress!
                for y in 0..<height {
                    let row = pixels + y * width * 4
                    let above = y == 0 ? nil : UnsafePointer(row - width * 4)
                    let from = input + y * width * 3
                    for component in 0..<3 {
                        // R, G, B in the stream; B, G, R in memory.
                        let place = 2 - component
                        var left = 0, upLeft = 0
                        for x in 0..<width {
                            let up = above.map { Int($0[x * 4 + place]) } ?? 0
                            let estimate = min(max(left + up - upLeft, 0), 255)
                            let value = UInt8(truncatingIfNeeded: estimate + Int(from[x * 3 + component]))
                            row[x * 4 + place] = value
                            left = Int(value)
                            upLeft = up
                        }
                    }
                    for x in 0..<width { row[x * 4 + 3] = 0xFF }
                }
            }
        }
    }

    // MARK: - Parts

    private static func filled(byteCount: Int, _ body: (UnsafeMutableRawBufferPointer) -> Void) -> Data {
        guard byteCount > 0 else { return Data() }
        // `Data(count:)` would write zeros first.
        let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: byteCount, alignment: 16)
        body(memory)
        return Data(bytesNoCopy: memory.baseAddress!, count: byteCount, deallocator: .custom { pointer, _ in
            pointer.deallocate()
        })
    }

    /// The bytes of a palette entry as they go into memory.
    private static func word<T: FixedWidthInteger>(_ bytes: Data, as type: T.Type) -> T {
        var value: T = 0
        withUnsafeMutableBytes(of: &value) { _ = bytes.copyBytes(to: $0) }
        return value
    }

    private static func expand<T: FixedWidthInteger>(
        _ indices: Data, colors: [T], width: Int, height: Int
    ) -> Data {
        // 256 entries, so an index needs no check.
        let table = (0..<256).map { colors[min($0, colors.count - 1)] }
        let twoColors = colors.count == 2
        let rowBytes = twoColors ? (width + 7) / 8 : width
        return filled(byteCount: width * height * MemoryLayout<T>.size) { output in
            let pixels = output.bindMemory(to: T.self).baseAddress!
            indices.withUnsafeBytes { source in
                precondition(source.count >= rowBytes * height)
                let input = source.bindMemory(to: UInt8.self).baseAddress!
                table.withUnsafeBufferPointer { table in
                    guard twoColors else {
                        for i in 0..<(width * height) { pixels[i] = table[Int(input[i])] }
                        return
                    }
                    for y in 0..<height {
                        let from = input + y * rowBytes, to = pixels + y * width
                        for x in 0..<width { to[x] = table[Int((from[x >> 3] >> (7 - UInt8(x & 7))) & 1)] }
                    }
                }
            }
        }
    }
}
