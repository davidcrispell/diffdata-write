import Accelerate
import CoreML
import Foundation

// An online, per-call estimate. One vector per speech segment, no enrollment
// or cross-call identity. Ambiguous and very short turns can stay unlabeled.
struct SpeakerGroups {
    private var centers = [[Float]]()
    private var counts = [Int]()

    static func unit(_ v: [Float]) -> [Float]? {
        let length = sqrt(v.reduce(Float(0)) { $0 + $1 * $1 })
        guard length.isFinite, length > 0.0001 else { return nil }
        return v.map { $0 / length }
    }
    mutating func assign(_ sample: [Float]) -> Int? {
        guard let v = Self.unit(sample), (centers.first?.count ?? v.count) == v.count else { return nil }
        let ranked = centers.indices.map { i in
            (i,zip(centers[i],v).reduce(Float(0)) { $0 + $1.0 * $1.1 })
        }.sorted { $0.1 > $1.1 }
        if let (index,score) = ranked.first, score >= 0.37 {
            guard ranked.count == 1 || score - ranked[1].1 > 0.06 else { return nil }
            let weight = Float(min(counts[index],12))
            if let updated = Self.unit(zip(centers[index],v).map { weight * $0 + $1 }) {
                centers[index] = updated
                counts[index] += 1
            }
            return index + 1
        }
        guard (ranked.first?.1 ?? 0) < 0.28, centers.count < 24 else { return nil }
        centers.append(v)
        counts.append(1)
        return centers.count
    }
}

// WeSpeaker takes mean-centered 80-channel log mel filter banks at 16 kHz.
// Use one serial worker per call so model loading and inference never block UI,
// audio callbacks or call verification. Nothing from this worker goes to disk.
actor CallSpeakers {
    static var bundled: URL? { Bundle.main.url(forResource:"wespeaker",withExtension:"mlmodelc") }
    private let url: URL
    private var model: MLModel?
    private var unavailable = false
    private var groups = SpeakerGroups()
    init(url: URL) { self.url = url }

    func label(_ pcm: [Float]) -> Int? {
        guard let vector = embedding(pcm), !Task.isCancelled else { return nil }
        return groups.assign(vector)
    }
    func embedding(_ pcm: [Float]) -> [Float]? {
        guard !Task.isCancelled, !unavailable, pcm.count >= 19_200,
              pcm.allSatisfy(\.isFinite), pcm.contains(where:{ abs($0) > 0.003 }) else { return nil }
        do {
            if model == nil {
                let config = MLModelConfiguration()
                config.computeUnits = .cpuOnly
                model = try MLModel(contentsOf:url,configuration:config)
            }
            guard let model, let mel = try Self.features(pcm), !Task.isCancelled else { return nil }
            let input = try MLDictionaryFeatureProvider(dictionary:["mel":MLFeatureValue(multiArray:mel)])
            guard let output = try model.prediction(from:input).featureValue(for:"embedding")?.multiArrayValue,
                  output.count == 256 else { return nil }
            return SpeakerGroups.unit((0..<256).map { output[$0].floatValue })
        } catch {
            unavailable = true
            return nil // A missing model must not cost a transcription.
        }
    }
    private static let window = (0..<400).map { Float(0.54 - 0.46 * cos(2 * Double.pi * Double($0) / 399)) }
    private static let filters: [[(Int,Float)]] = {
        func mel(_ hz: Double) -> Double { 1127 * log(1 + hz / 700) }
        let low = mel(20), step = (mel(8000) - low) / 81
        return (1...80).map { m in
            var filter = [(Int,Float)]()
            for bin in 1..<256 {
                let distance = abs((mel(Double(bin)*16000/512)-low)/step - Double(m))
                if distance < 1 { filter.append((bin,Float(1-distance))) }
            }
            return filter
        }
    }()
    private static func features(_ pcm: [Float]) throws -> MLMultiArray? {
        guard let fft = vDSP_DFT_zop_CreateSetup(nil,512,.FORWARD) else { return nil }
        defer { vDSP_DFT_DestroySetup(fft) }
        let frames = (pcm.count - 400) / 160 + 1
        let length = [100,200,300,500,750,1000,1500].first { $0 >= frames } ?? 1500
        var signal = [Float](repeating:0,count:512), imag = signal, real = signal, power = signal
        let zero = signal
        var features = [Float](repeating:0,count:frames*80), means = [Float](repeating:0,count:80)
        for t in 0..<frames {
            if Task.isCancelled { return nil }
            let offset = t * 160
            let mean = pcm[offset..<(offset+400)].reduce(0,+) / 400
            var previous = pcm[offset] - mean
            for j in 0..<400 {
                let current = pcm[offset+j] - mean
                signal[j] = (current - 0.97 * previous) * window[j] * 32768
                previous = current
            }
            vDSP_DFT_Execute(fft,signal,zero,&real,&imag)
            for bin in 0..<256 { power[bin] = real[bin] * real[bin] + imag[bin] * imag[bin] }
            for b in 0..<80 {
                var energy: Float = 0
                for (bin,weight) in filters[b] { energy += power[bin] * weight }
                let value = log(max(energy,Float.ulpOfOne))
                means[b] += value
                features[t*80+b] = value
            }
        }
        let result = try MLMultiArray(shape:[1,NSNumber(value:length),80],dataType:.float16)
        #if arch(arm64)
        let values = result.dataPointer.assumingMemoryBound(to:Float16.self)
        #endif
        for b in 0..<80 {
            let mean = means[b] / Float(frames)
            for t in 0..<length {
                let value = features[(t % frames)*80+b] - mean
                #if arch(arm64)
                values[t*80+b] = Float16(value)
                #else
                result[t*80+b] = NSNumber(value:value)
                #endif
            }
        }
        return result
    }
}
