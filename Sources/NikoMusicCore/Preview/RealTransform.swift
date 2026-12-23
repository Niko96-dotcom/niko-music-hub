import Accelerate
import Foundation

/// The magnitudes of a real signal's Fourier transform, for one fixed power-of-two length.
struct RealTransform {
    let length: Int
    private let fft: vDSP.FFT<DSPSplitComplex>
    private var real: [Float]
    private var imaginary: [Float]

    init?(length: Int) {
        guard length > 2, length.nonzeroBitCount == 1,
              let fft = vDSP.FFT(log2n: vDSP_Length(length.trailingZeroBitCount), radix: .radix2, ofType: DSPSplitComplex.self)
        else { return nil }
        self.length = length
        self.fft = fft
        real = [Float](repeating: 0, count: length / 2)
        imaginary = real
    }

    /// Writes bin 0 to `length / 2 - 1` of `signal` (`length` samples) to `magnitudes`.
    /// They are twice the textbook size, as vDSP leaves them; bin 0 holds the constant part.
    mutating func magnitudes(of signal: [Float], into magnitudes: inout [Float]) {
        let half = vDSP_Length(length / 2)
        real.withUnsafeMutableBufferPointer { realPart in
            imaginary.withUnsafeMutableBufferPointer { imaginaryPart in
                guard let realBase = realPart.baseAddress, let imaginaryBase = imaginaryPart.baseAddress else { return }
                var split = DSPSplitComplex(realp: realBase, imagp: imaginaryBase)
                signal.withUnsafeBytes { bytes in
                    guard let complex = bytes.bindMemory(to: DSPComplex.self).baseAddress else { return }
                    vDSP_ctoz(complex, 2, &split, 1, half)
                }
                fft.forward(input: split, output: &split)
                // vDSP packs the highest frequency into bin 0's imaginary part; no caller needs it.
                imaginaryBase[0] = 0
                vDSP_zvabs(&split, 1, &magnitudes, 1, half)
            }
        }
    }
}
