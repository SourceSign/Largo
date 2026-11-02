import AVFoundation
import Accelerate
import CoreML

/// Splits a song into instruments (stems) with the Demucs model (`Demucs.mlpackage`, made by
/// Experiments/StemSeparation/convert.py), on the device. The stems are written as AAC files
/// (sample-accurate, about 5 MB each per 4 minutes) while the separation runs.
///
/// Core ML runs only Demucs' network; the STFT before it and the inverse STFT after it are
/// done here, matching `torch.stft`/`torch.istft` as Demucs calls them.
nonisolated enum StemSeparator {
    static let sampleRate = 44_100.0
    /// The model works on 7.8 s segments; they overlap by 25 % and are cross-faded.
    static let segment = 343_980
    static let stride = segment * 3 / 4
    static let fftSize = 4096
    static let hop = 1024
    static let bins = 2048 // the model drops the Nyquist bin
    static let frames = 336 // segment / hop, rounded up
    static let fileExtension = "m4a"

    enum Failure: LocalizedError {
        case modelMissing, unreadable
        var errorDescription: String? {
            switch self {
            case .modelMissing: "Demucs.mlpackage isn't in the app. Create it with Experiments/StemSeparation/convert.py."
            case .unreadable: "The song couldn't be read."
            }
        }
    }

    /// Separates the song into `folder` (one `<stem>.m4a` per instrument) and returns the stem names.
    /// Throws CancellationError when the task is cancelled.
    static func separate(url: URL, into folder: URL, progress: @escaping @Sendable (Double) -> Void) throws -> [String] {
        let start = Date()
        guard let modelURL = Bundle.main.url(forResource: "Demucs", withExtension: "mlmodelc") else { throw Failure.modelMissing }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndGPU // the Neural Engine produces garbage (fp16 overflow)
        let model = try MLModel(contentsOf: modelURL, configuration: config)
        // The stem names are stored in the model by convert.py (4 or 6, depending on the model).
        let metadata = model.modelDescription.metadata[.creatorDefinedKey] as? [String: String]
        guard let stems = metadata?["stems"]?.components(separatedBy: ",") else { throw Failure.modelMissing }

        let (mix, mean, std) = try normalizedStereo(url: url)
        let n = mix[0].count

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let writers = try stems.map { try StemWriter(url: folder.appending(path: "\($0).\(fileExtension)"), mean: mean, std: std) }

        let stft = try STFT()
        let mixInput = try MLMultiArray(shape: [1, 2, segment as NSNumber], dataType: .float32)
        let specInput = try MLMultiArray(shape: [1, 4, bins as NSNumber, frames as NSNumber], dataType: .float32)
        // Triangular cross-fade weights, as in demucs.apply.
        let weight = (0..<segment).map { Float($0 < segment / 2 ? $0 + 1 : segment - $0) }
        // Only one segment is kept: once the next segment starts, the samples before it are final
        // and get written, so memory doesn't grow with the song's length.
        var window = [[Float]](repeating: [Float](repeating: 0, count: segment), count: stems.count * 2)
        var windowWeight = [Float](repeating: 0, count: segment)

        var offset = 0
        while true {
            try Task.checkCancellation()
            let count = min(segment, n - offset)
            for channel in 0..<2 {
                var chunk = [Float](repeating: 0, count: segment)
                chunk.replaceSubrange(0..<count, with: mix[channel][offset..<offset + count])
                let pointer = mixInput.dataPointer.assumingMemoryBound(to: Float.self) + channel * segment
                chunk.withUnsafeBufferPointer { pointer.update(from: $0.baseAddress!, count: segment) }
                stft.forward(chunk, into: specInput, channel: channel)
            }

            let result = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["mix": mixInput, "spec": specInput]))
            guard let specOut = result.featureValue(for: "spec_out")?.multiArrayValue,
                  let waveOut = result.featureValue(for: "wave_out")?.multiArrayValue else { throw Failure.unreadable }

            let waveStrides = waveOut.strides.map(\.intValue)
            waveOut.withUnsafeBufferPointer(ofType: Float.self) { wave in
                for stem in 0..<stems.count {
                    for channel in 0..<2 {
                        // Each stem is the inverse STFT of the frequency branch plus the time branch.
                        var samples = stft.inverse(specOut, stem: stem, channel: channel)
                        let row = wave.baseAddress! + stem * waveStrides[1] + channel * waveStrides[2]
                        vDSP_vadd(samples, 1, row, vDSP_Stride(waveStrides[3]), &samples, 1, vDSP_Length(segment))
                        window[stem * 2 + channel].withUnsafeMutableBufferPointer { w in
                            vDSP_vma(samples, 1, weight, 1, w.baseAddress!, 1, w.baseAddress!, 1, vDSP_Length(count))
                        }
                    }
                }
            }
            windowWeight.withUnsafeMutableBufferPointer { w in
                vDSP_vadd(w.baseAddress!, 1, weight, 1, w.baseAddress!, 1, vDSP_Length(count))
            }

            let isLast = offset + segment >= n
            let final = isLast ? count : stride
            for (index, writer) in writers.enumerated() {
                try writer.write(left: window[index * 2], right: window[index * 2 + 1], weight: windowWeight, count: final)
            }
            progress(Double(offset + count) / Double(n))
            if isLast { break }

            // Move the overlap to the front for the next segment.
            for i in window.indices { window[i] = Array(window[i][stride...]) + [Float](repeating: 0, count: stride) }
            windowWeight = Array(windowWeight[stride...]) + [Float](repeating: 0, count: stride)
            offset += stride
        }
        #if DEBUG
        print(String(format: "Stems: %.0f s of audio separated in %.1f s", Double(n) / sampleRate, Date().timeIntervalSince(start)))
        #endif
        return stems
    }

    // MARK: Audio files

    /// The song as two channels at 44.1 kHz (mono is duplicated).
    private static func readStereo(url: URL) throws -> [[Float]] {
        let file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw Failure.unreadable
        }
        try file.read(into: input)
        let channelCount = min(source.channelCount, 2)
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: channelCount, interleaved: false) else { throw Failure.unreadable }
        var buffer = input
        if source.sampleRate != sampleRate || source.channelCount != channelCount {
            guard let converter = AVAudioConverter(from: source, to: target),
                  let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity:
                    AVAudioFrameCount(Double(input.frameLength) * sampleRate / source.sampleRate) + 4096) else {
                throw Failure.unreadable
            }
            var delivered = false
            var error: NSError?
            converter.convert(to: output, error: &error) { _, status in
                if delivered {
                    status.pointee = .endOfStream
                    return nil
                }
                delivered = true
                status.pointee = .haveData
                return input
            }
            if let error { throw error }
            buffer = output
        }
        guard let data = buffer.floatChannelData else { throw Failure.unreadable }
        let length = Int(buffer.frameLength)
        let left = Array(UnsafeBufferPointer(start: data[0], count: length))
        let right = channelCount > 1 ? Array(UnsafeBufferPointer(start: data[1], count: length)) : left
        return [left, right]
    }

    /// The song as two channels at 44.1 kHz, normalized like Demucs does (by the mean and standard
    /// deviation of the whole song), plus that mean and deviation to undo it.
    private static func normalizedStereo(url: URL) throws -> (mix: [[Float]], mean: Float, std: Float) {
        let audio = try readStereo(url: url)
        let n = audio[0].count
        guard n > 1 else { throw Failure.unreadable }
        let mono = vDSP.multiply(0.5, vDSP.add(audio[0], audio[1]))
        let mean = vDSP.mean(mono)
        let std = max((vDSP.sumOfSquares(vDSP.add(-mean, mono)) / Float(n - 1)).squareRoot(), 1e-8)
        return (audio.map { vDSP.multiply(1 / std, vDSP.add(-mean, $0)) }, mean, std)
    }

    /// Writes one stem as AAC, piece by piece.
    private final class StemWriter {
        let file: AVAudioFile
        let mean: Float
        let std: Float

        init(url: URL, mean: Float, std: Float) throws {
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: StemSeparator.sampleRate,
                                           AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000]
            file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            self.mean = mean
            self.std = std
        }

        /// Writes the first `count` samples: the cross-faded sum divided by the summed weights, de-normalized.
        func write(left: [Float], right: [Float], weight: [Float], count: Int) throws {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)),
                  let data = buffer.floatChannelData else { throw Failure.unreadable }
            buffer.frameLength = AVAudioFrameCount(count)
            var mean = mean, std = std
            for (c, samples) in [left, right].enumerated() {
                vDSP_vdiv(weight, 1, samples, 1, data[c], 1, vDSP_Length(count))
                vDSP_vsmsa(data[c], 1, &std, &mean, data[c], 1, vDSP_Length(count))
            }
            try file.write(from: buffer)
        }
    }

    // MARK: STFT

    /// The STFT as Demucs computes it: Hann window of 4096, hop 1024, "ortho" normalization,
    /// reflect padding so that a segment gives exactly 336 frames.
    private final class STFT {
        let forwardDFT: vDSP.DiscreteFourierTransform<Float>
        let inverseDFT: vDSP.DiscreteFourierTransform<Float>
        /// Periodic Hann window, like torch.hann_window.
        let window = (0..<StemSeparator.fftSize).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(StemSeparator.fftSize)) }
        let scale = 1 / Float(StemSeparator.fftSize).squareRoot()
        /// Demucs pads by 3/4 hop on each side (plus the rest to fill the last hop), then
        /// torch.stft adds half a window on each side.
        let padLeft = StemSeparator.hop / 2 * 3
        let center = StemSeparator.fftSize / 2
        /// Sum of the squared windows at each sample, which the inverse STFT divides by.
        let envelope: [Float]

        init() throws {
            let n = StemSeparator.fftSize
            forwardDFT = try vDSP.DiscreteFourierTransform(count: n, direction: .forward,
                                                           transformType: .complexComplex, ofType: Float.self)
            inverseDFT = try vDSP.DiscreteFourierTransform(count: n, direction: .inverse,
                                                           transformType: .complexComplex, ofType: Float.self)
            var envelope = [Float](repeating: 0, count: n + StemSeparator.hop * (StemSeparator.frames + 3))
            let squared = vDSP.square(window)
            for frame in 0..<(StemSeparator.frames + 4) {
                envelope.withUnsafeMutableBufferPointer { e in
                    let dst = e.baseAddress! + frame * StemSeparator.hop
                    vDSP_vadd(dst, 1, squared, 1, dst, 1, vDSP_Length(n))
                }
            }
            self.envelope = envelope
        }

        /// Writes one channel's spectrogram into the model input (real and imaginary parts
        /// as channels 2c and 2c+1, shape [1, 4, 2048, 336]).
        func forward(_ signal: [Float], into spec: MLMultiArray, channel: Int) {
            let n = StemSeparator.fftSize, hop = StemSeparator.hop
            let padRight = padLeft + StemSeparator.frames * hop - signal.count
            let padded = reflectPad(reflectPad(signal, padLeft, padRight), center, center)
            var re = [Float](repeating: 0, count: n), im = [Float](repeating: 0, count: n)
            var outRe = [Float](repeating: 0, count: n), outIm = [Float](repeating: 0, count: n)
            let strides = spec.strides.map(\.intValue)
            let base = spec.dataPointer.assumingMemoryBound(to: Float.self)
            var one: Float = 1
            for frame in 0..<StemSeparator.frames {
                // Demucs drops the first two frames of torch.stft's output.
                let start = (frame + 2) * hop
                padded.withUnsafeBufferPointer { p in
                    vDSP_vmul(p.baseAddress! + start, 1, window, 1, &re, 1, vDSP_Length(n))
                }
                vDSP.multiply(scale, re, result: &re)
                vDSP.clear(&im)
                forwardDFT.transform(inputReal: re, inputImaginary: im, outputReal: &outRe, outputImaginary: &outIm)
                let realRow = base + (channel * 2) * strides[1] + frame * strides[3]
                let imagRow = base + (channel * 2 + 1) * strides[1] + frame * strides[3]
                vDSP_vsmul(outRe, 1, &one, realRow, vDSP_Stride(strides[2]), vDSP_Length(StemSeparator.bins))
                vDSP_vsmul(outIm, 1, &one, imagRow, vDSP_Stride(strides[2]), vDSP_Length(StemSeparator.bins))
            }
        }

        /// One stem's channel from the model's spectrogram output ([1, 4, 4, 2048, 336]), `segment` samples long.
        func inverse(_ spec: MLMultiArray, stem: Int, channel: Int) -> [Float] {
            let n = StemSeparator.fftSize, hop = StemSeparator.hop, bins = StemSeparator.bins
            let strides = spec.strides.map(\.intValue)
            var signal = [Float](repeating: 0, count: envelope.count)
            var re = [Float](repeating: 0, count: n), im = [Float](repeating: 0, count: n)
            var outRe = [Float](repeating: 0, count: n), outIm = [Float](repeating: 0, count: n)
            var one: Float = 1, minusOne: Float = -1
            spec.withUnsafeBufferPointer(ofType: Float.self) { buffer in
                let realBase = buffer.baseAddress! + stem * strides[1] + (channel * 2) * strides[2]
                let imagBase = buffer.baseAddress! + stem * strides[1] + (channel * 2 + 1) * strides[2]
                for frame in 0..<StemSeparator.frames {
                    // Bins 0..<2048 from the model, 2048 (Nyquist) is zero, the rest mirrored (conjugate).
                    vDSP_vsmul(realBase + frame * strides[4], vDSP_Stride(strides[3]), &one, &re, 1, vDSP_Length(bins))
                    vDSP_vsmul(imagBase + frame * strides[4], vDSP_Stride(strides[3]), &one, &im, 1, vDSP_Length(bins))
                    re[bins] = 0
                    im[bins] = 0
                    re.withUnsafeMutableBufferPointer { r in
                        vDSP_vsmul(r.baseAddress! + 1, 1, &one, r.baseAddress! + n - 1, -1, vDSP_Length(bins - 1))
                    }
                    im.withUnsafeMutableBufferPointer { i in
                        vDSP_vsmul(i.baseAddress! + 1, 1, &minusOne, i.baseAddress! + n - 1, -1, vDSP_Length(bins - 1))
                    }
                    inverseDFT.transform(inputReal: re, inputImaginary: im, outputReal: &outRe, outputImaginary: &outIm)
                    // The two frames Demucs dropped on each side are zero, so this frame sits at (frame + 2) hops.
                    vDSP.multiply(scale, outRe, result: &outRe)
                    signal.withUnsafeMutableBufferPointer { s in
                        let dst = s.baseAddress! + (frame + 2) * hop
                        vDSP_vma(outRe, 1, window, 1, dst, 1, dst, 1, vDSP_Length(n))
                    }
                }
            }
            let first = center + padLeft
            return vDSP.divide(Array(signal[first..<first + StemSeparator.segment]),
                               Array(envelope[first..<first + StemSeparator.segment]))
        }

        /// Pads like torch's "reflect" mode: mirrored around the first and last sample.
        private func reflectPad(_ x: [Float], _ left: Int, _ right: Int) -> [Float] {
            var result = [Float]()
            result.reserveCapacity(left + x.count + right)
            for i in 0..<left { result.append(x[left - i]) }
            result.append(contentsOf: x)
            for i in 0..<right { result.append(x[x.count - 2 - i]) }
            return result
        }
    }
}
