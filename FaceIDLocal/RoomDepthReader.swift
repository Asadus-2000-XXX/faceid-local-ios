import CoreVideo

enum RoomDepthReader {
    static func read(_ depth: CVPixelBuffer, confidence: CVPixelBuffer?) -> RoomDepthGrid? {
        let kind = CVPixelBufferGetPixelFormatType(depth)
        let half = kind == kCVPixelFormatType_DepthFloat16 || kind == kCVPixelFormatType_OneComponent16Half
        guard half || kind == kCVPixelFormatType_DepthFloat32 || kind == kCVPixelFormatType_OneComponent32Float,
              CVPixelBufferLockBaseAddress(depth, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(depth, .readOnly) }
        let width = CVPixelBufferGetWidth(depth), height = CVPixelBufferGetHeight(depth)
        let depthStride = CVPixelBufferGetBytesPerRow(depth)
        guard width > 0, height > 0, depthStride >= width * (half ? 2 : 4),
              let depthBase = CVPixelBufferGetBaseAddress(depth) else { return nil }

        let gradeMap: CVPixelBuffer?
        if let confidence, CVPixelBufferGetPixelFormatType(confidence) == kCVPixelFormatType_OneComponent8,
           CVPixelBufferGetWidth(confidence) == width, CVPixelBufferGetHeight(confidence) == height,
           CVPixelBufferLockBaseAddress(confidence, .readOnly) == kCVReturnSuccess {
            gradeMap = confidence
        } else { gradeMap = nil }
        defer { if let gradeMap { CVPixelBufferUnlockBaseAddress(gradeMap, .readOnly) } }
        let gradeStride = gradeMap.map(CVPixelBufferGetBytesPerRow) ?? 0
        let gradeBase = gradeMap.flatMap(CVPixelBufferGetBaseAddress)

        var values = [UInt16](repeating: 0, count: height * width)
        var valid = 0
        for y in 0..<height {
            let row = depthBase.advanced(by: y * depthStride)
            let grades = gradeBase?.advanced(by: y * gradeStride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                if let grades, grades[x] == 0 { continue }
                let z = half ? float16(row.loadUnaligned(fromByteOffset: x * 2, as: UInt16.self)) :
                    row.loadUnaligned(fromByteOffset: x * 4, as: Float.self)
                if z.isFinite, (0.21...5).contains(z) {
                    values[y * width + x] = UInt16((z * 1000).rounded())
                    valid += 1
                }
            }
        }
        guard valid >= min(32, max(4, width * height / 20)) else { return nil }
        return RoomDepthGrid(width: width, height: height, millimeters: values)
    }

    private static func float16(_ bits: UInt16) -> Float {
        let exponent = (bits >> 10) & 31
        let mantissa = bits & 1023
        if exponent == 31 || (bits & 0x8000) != 0 { return .nan }
        if exponent == 0 { return Float(mantissa) * 0.000000059604645 }
        return Float(bitPattern: (UInt32(exponent + 112) << 23) | (UInt32(mantissa) << 13))
    }
}
