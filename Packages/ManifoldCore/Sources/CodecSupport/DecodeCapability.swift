//
//  DecodeCapability.swift — can this Mac decode a format? Answered by decoding a known-good picture of it.
//
//  VideoToolbox has no call that answers this per chroma format and bit depth (`VTIsHardwareDecodeSupported` takes a codec
//  type only), and a session that creates proves nothing: H.264 4:2:2 in software creates and then fails its first frame
//  with −8969 (docs/COLOR_MANAGEMENT_FINDINGS.md §6.10). So this decodes one.
//
//  ⚠️ "CAN DECODE", NOT "HAS HARDWARE". VideoToolbox picks hardware or software, as it does for the file. HEVC 4:2:2 has a
//  software decoder, so a Mac without hardware for it still plays it, and a damaged one there is damaged, not undecodable.
//

import CoreMedia
import SPSColor
import VideoToolbox

public enum DecodeCapability: Equatable, Sendable {
    case canDecode
    case cannotDecode
    /// No reference picture of this format, or VideoToolbox would not decode the plain 4:2:0 one either: nothing is claimed.
    case unknown

    /// `decode` is injected so a test can stand in for a Mac without the hardware.
    /// The format's picture is tried twice, because VideoToolbox gives the same failure for "no hardware" and "hardware busy".
    public static func check(_ format: SPSFormat?,
                             decode: (ReferencePicture) -> Bool = { $0.decodes() }) -> DecodeCapability {
        guard let format, format.bitDepthLuma == format.bitDepthChroma,
              let picture = ReferencePicture.of(format.codec, chromaFormatIdc: format.chromaFormatIdc, bitDepth: format.bitDepthLuma),
              let control = ReferencePicture.of(format.codec, chromaFormatIdc: 1, bitDepth: 8) else { return .unknown }
        if decode(picture) { return .canDecode }
        guard decode(control) else { return .unknown }
        return decode(picture) ? .canDecode : .cannotDecode
    }
}

/// One 320×192 keyframe of FFmpeg's `testsrc2` per format, made with x264 and x265 (SEI removed).
public struct ReferencePicture: Sendable {
    public let codec: SPSFormat.Codec
    public let chromaFormatIdc: Int
    public let bitDepth: Int
    /// SPS, PPS (H.264) or VPS, SPS, PPS (HEVC), base64.
    let parameterSets: [String]
    /// The slices, each after a 4-byte length, base64.
    let picture: String

    static func of(_ codec: SPSFormat.Codec, chromaFormatIdc: Int, bitDepth: Int) -> ReferencePicture? {
        all.first { $0.codec == codec && $0.chromaFormatIdc == chromaFormatIdc && $0.bitDepth == bitDepth }
    }

    /// Whether VideoToolbox decodes it here. `allowHardware: false` asks its software decoders alone. Blocks for the decode:
    /// not for the main thread.
    public func decodes(allowHardware: Bool = true) -> Bool {
        guard let format = formatDescription(), let sample = sampleBuffer(format) else { return false }
        let spec = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: allowHardware] as CFDictionary
        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: spec,
                                           imageBufferAttributes: nil, outputCallback: nil,
                                           decompressionSessionOut: &session) == noErr, let session else { return false }
        defer { VTDecompressionSessionInvalidate(session) }
        // The call returns 0 even when the frame fails: the status that counts is the one in the callback.
        let result = Result()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            result.set(status == noErr && image != nil)
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        return status == noErr && result.value
    }

    private final class Result: @unchecked Sendable {
        private let lock = NSLock()
        private var ok = false
        func set(_ v: Bool) { lock.lock(); ok = v; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return ok }
    }

    private func formatDescription() -> CMFormatDescription? {
        let sets = parameterSets.compactMap { Data(base64Encoded: $0) }.map { [UInt8]($0) }
        let sizes = sets.map(\.count)
        // One buffer for all of them, so every pointer is valid for the whole call.
        let flat = sets.flatMap { $0 }
        return flat.withUnsafeBufferPointer { buffer -> CMFormatDescription? in
            guard let base = buffer.baseAddress else { return nil }
            var at = 0
            let pointers = sizes.map { size -> UnsafePointer<UInt8> in defer { at += size }; return base + at }
            var out: CMFormatDescription?
            let status = codec == .h264
                ? CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: sizes.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &out)
                : CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: sizes.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &out)
            return status == noErr ? out : nil
        }
    }

    private func sampleBuffer(_ format: CMFormatDescription) -> CMSampleBuffer? {
        guard let data = Data(base64Encoded: picture) else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: data.count, flags: 0, blockBufferOut: &block) == noErr, let block,
              data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                                   offsetIntoDestination: 0, dataLength: data.count) }) == noErr
        else { return nil }
        var size = data.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    static let all: [ReferencePicture] = [
        .init(codec: .h264, chromaFormatIdc: 1, bitDepth: 8,
              parameterSets: ["Z2QADKzZQUGbARAAAAMAEAAAAwMA8UKZYA==", "aOvgSSyL"],
              picture: "AAACt2WIhAB3KSZCQcUL1OUlv7eXtpIsOXJH9W0qpEukU8LAhccFLx+UAeqOHvAWUVqrD7h103kzZRcAOran9QL2Vs1IFJDQFYJYZijCH8ZMid"
                + "JOKgncML6NwIWCcidvlRLS7UgMZHdL/wjs18/Wor3d7Fw8B5dJw7o0D/rt5gMFa1TcBDrRNfHwmgE6jVGUiX50q8/zgKcZYbxhwSQF/Dtb4ESn"
                + "fyRvRkFcFQ2WmFxQSylcQoEGHgWkUoeV5loYKZL/g9Nt9ct+lDrUEC5vDKqdrGpG5UFtku/Wc9D+kxxBAy25x0oUd93DdcHA3X7AmMP90vTQyT"
                + "sv0W5R/iumV46Y4TLSLIcXG03MVg8dDie7zzZPd47/vEFqCQBBcvXCWzzu1nRCpGtW3Mdqtf7ijenNy9hpA3EJkklJjOTE6vVPWkFVhDMyUHcj"
                + "g0WOs6Mm3KKjf4M0E34Wi6OUVg26Mk0OM4ZhT5E47qfp8Ftd7Ysnl+xyooX558jpSSnnIx8dFR8aTIJFjycL2WUGAT4Y5mGBpmmoz+iqxXYVV+"
                + "z+Xnhuv/X/TLwxmVz98dApdHDTJXNcJSMXJ8WaSGvJEgEIfZsyxE+U44WnFGKDx5pyG9pJPBItH+HP9ZcvhiBDrK3WxGzpb/4uo/pwEFIYMrEv"
                + "+dM8xCesjUIZAaRk2zIAugQ313HDneM70cBHPLN1Y8FHc9FvEoXK8P6Et8zr67bQoiyTAGdWKUosYO9T4wTYug14tNaJiACoJfIezZLw10mBKE"
                + "QIgKJbDa8UeyfM423IY15c8O8YR+elj7WO5jNKx2dov5msYEcxdGfGt1rww99Im8E1p++lFj3msqaf9FyrSFpcprYFyySt4Vz2YGG0dxA0r+ke"
                + "+2CwRZ385g1MVJ9gwg67EjLfoC0WqZjdYqSPxHi1JljHDQ847avh"),
        .init(codec: .h264, chromaFormatIdc: 1, bitDepth: 10,
              parameterSets: ["Z24ADKbNlBQZsBEAAAMAAQAAAwAwDxQplg==", "aOvgSSyL"],
              picture: "AAACuWWIhAB3KSZCQcUL1OUlv7eXtpIsOXJH9W0qpEukU8LAhccFLx+KBKin4idPLcs+HaFMZreTAA8d0B+FOgCp//RmHXW223DGx6l4smRvXs"
                + "ipsttnIvdKmGnIlP628ydJ+lCdgc1FRBkNOHz9aBfUPS8tbcX3KM3ZjesTatE4bIHz/7xsSnPGuFmT+NNG4NJszlI5LL+JWBfw+2ToSVLslVYv"
                + "Dc/5J9rT4ahqOhH5N/i/EA55Xdbejlv4GsvQyzyxn6JlpNqRiUciS5csXVdLUWIQoPuNk0K97XY8z6W4NtKlXd5acCZceBt/ytpnifCPX3xgPF"
                + "+YCs+wu7F93cTdYebrsX1Qu03u8UMmBEtD5HB3rdSlg+obY5ltMkSAGroYlNBvSfinCyqHyiu53FqmTHay4ZVfFYqFlJPdCHjyrSduSR209Xmv"
                + "0jU8GSdr0l/cXBc+8SIUHsjRT7OwcfLFOQu9WluXIa9PO0FgZrmx0AGn3GHp+ThvNJvmGlwybA8zOMu9o4P2YPRwcPmjRphAgKz5g/hC9PJ9Jq"
                + "NCGw3xN/PDdf+v+mjI/8HxEh90cMwo3ggKBUUESeVIKueqtBix1pBDYNQ+HrNmHVN+2g4G4S2YDij+xH+HP9ZXRjv82fs0zmDxrnsixIWoxR/G"
                + "+eKcYumhJPAnrI1O+buXezynqhcml8XTGNVo//taK9x3cxJ58GvY+R/SpX6eATcYNJv6SBhpmBg75sU82p8YAo0Rd7Q41uTCxlhBvkYZrGtN84"
                + "yqOnCCBQfIO4Mmyw8vSyEKX8iUp8vEGtPe+i5uPt4j1s7Rlmw+6ak5/FDCfdfIUVkZDyR7SCDeIJ0tYjpZeMohl/lN1Y07odrEgPRXC3tGup29"
                + "/CrbzIjos9Yf4Qgrxix16WUMeIuOrVJ7Qw16XdPiEtpNoCgygVtasXE="),
        .init(codec: .h264, chromaFormatIdc: 2, bitDepth: 8,
              parameterSets: ["Z3oADLzZQUGbARAAAAMAEAAAAwMA8UKZYA==", "aOvgSSyL"],
              picture: "AAADemWIhAB3KT0ZVpvwpa0yZ9j281TUXrSeILCUm9Bo1I+mv7GFhD6vIvqOFvtNUi9XPfHBteOM2qZh1K8beqrNmFykfqTMPAiVH+6rlwA6t4"
                + "j/ZpIAZjVIFJGLkew9m+GZ/lJQpqix3E+vIllwszH7dzr101zcMANbkVnFXqzoZ10HMtOV/sbyPs73a4lwCo+HghgpvtOEAIexyXUXuIuVjQoJ"
                + "dpxEtLxOU/nMIHjxlI5K+9/ReJsHDghizCmbt7MQV3eGUmRwySrNR0zpw6UCuyx15oRVtSGfbyj6HtHyKewvoWWyHMqCKUEeZvA+2qLyqC9e1i"
                + "iJKfTJUDZD8fMRqsddGbHKPZsrQEcIbX6xat8wiq5+qBKb1hrT5NjpSXUlYl8YFY2Q+lOTmLGcBXVvvClEAaIEGQljF2SbTV1TNSVvs7cDHxAZ"
                + "brFB9PSrznpAlOBvQM/QgyBlkgPpqF8pAyetzkGsjCvVmDzfW9cqOxDOSf1uFGwbA/CaPJFrg8mUYcWvWXVJSxqZEQ3EKEd2IjYN1BPhMdcnhC"
                + "161J6Th3OkT1xvNUXN16WNQ6R3fFsxFfq815O8bzkt/zxH+B2ZgR/qJdpR/ernkXbTRFEBdWg9Yc6mgVfofGysku4RtgUMLDQ67ZAHeK2fcTfd"
                + "O3+yasCgnd0bxSljOzuaEyXr2l41CrzFcNaq8z3T5blT/+EEbXKdFR9YRAL9SZ12uF3v2UGHLF+aC4Z3hGJJPCsRU791OoSH/nZyMSelsDEIEM"
                + "7sikUuydQPpyKVR2shY4Nx2eTNVOYOCAGGCXb8em9nSUx7MfwhwDR/Pl/54n10cphLecXyWui7ZbO3IirpLnZF0cS08fNNcZn1CFwq4ip/cIBW"
                + "gH+Hc4mO8DMWK3+aGmtZMlscomiW3W/F22PzKJx+cT5zs0fdofc2yC0UhCyiGssOD8yw+eb+Us6Mi0GBHc06PlrWHDGtZU3x3wiveCEaqUfxXS"
                + "MHqLisq3CBBIEstPq/4tw+OF8r3AYlAn5dMIyZFuRJMv4ykINAFv+CkvBP6SSLOTFRb4iznqBxzsHvnSnV3n69MlmapaFrSjc8Mb7EM7zTyY0h"
                + "IpmnKl2vNTnn5WwehLHyHqv/tinw/vsAzGZbkX7oBmuzXCCk/A0p+jBDJQYiyhpuYCQAHzc9UcsTxikyvJ4HHn1vM/zx"),
        .init(codec: .h264, chromaFormatIdc: 2, bitDepth: 10,
              parameterSets: ["Z3oADLbNlBQZsBEAAAMAAQAAAwAwDxQplg==", "aOvgSSyL"],
              picture: "AAADkmWIhAB3KT0ZVpvwpa0yZ9j281TUXrSeIK+0Mx/VJy8CYWEPq8i+o4VyICM71c99x+mzHul9Z429U5QwuXz9O4eXmiEb8fRgA8d4L//iZ5"
                + "roKn+dGYd3bkgQwYiAvvFf0tzqrJ6UNdfTJK+dkW0HqSjCN+0lnJ0yMnBpfnXeLLTWSji34AZNx8ZBbU3jpSn8mADSj3PJThDoKy3QkFeA3qbc"
                + "I5NlDga0CflG9pJo3IS7vMXzSOkAArZAaYc5OP7/dkdX/aKy/MpS0KgNWc+vZ8Uc+8ZQfbqoKxiaWvb3rSUYwcGo8BxlkmMB3nEZTvRtk3liM6"
                + "d1bRaXlUGr16gdJVwWuYEC9U2IZO44KMHVzGiN9k/y8F6dS4cAg2NIyTaP0rybYSkuZf7M7McrG1HUVKMtDWZDeTtgRpeuFd7M8jkAILf8Jh+N"
                + "tfGXrRP32J2obX7jKF3GNHP0FO66O952uHiMXsJkHQSIL5SBjUTFWoq67yEtMBAbxabGarrTJK+GtE7LSH6YDbtad0G3TAwHEjruo88txJbtRe"
                + "f+XjT41bBNAYCkYLe4rvM6udXbFMx/6CJ1vk9xyJ00pBZwidc3YK8GeyF5JPHObZCs42vlC4oRHGFNVhQqB2b6XsD9Vowcn0cuDWsQZylPtldT"
                + "I63RZYrX8Y/b1lbMcTQu7IHwVbyqhOODk+7LqKnCCKUw7umS+GGlao6kT/juEIm+Yuv4g7rSK7GvOd+sjj9e2XAdjIvsbFLSbLNYv1WbhJldAH"
                + "LYOB2EApqIzoA0jm1ox3v/qluHxagoiC8yqqnoMDge0wO7cBzeGk0s9g57sAh067kC4Xdu165kSOUgUINlnVxvxKjjXUtxI5rOxF7NFIcmX+Cx"
                + "+F5Wz8tgVYp44SL01H6dOU4COPzVfnS0lJ4eVVsQAkd63/RbW99IBdqC3A/XuhuEgXCZqUtOPvgBQh0LL0Q/LEm/dvfZjWotEsELsmKhGMJcNF"
                + "II/+eiLHKZLgwY4M+1+4fEupxAlYLx+jkCY9FSqEt+PtzCQl14+BHv4zJk59yN5YOHpGsr64eDm26/QfI0l2huFh8Cn+wGpYmKk0tEWYKS4/iW"
                + "JvyP+rq12Dnjz/YeiSnD0RzMLVMxl+2+bpFunfodLDzSJlb5tgdEyX4VAPgSqlbNzv4LHQyQWPmpHZ6fCgAtnh6yeUQLg1rWrx6CBw4Lb6/xa1"
                + "TdBaBjJCUFFNlh"),
        .init(codec: .h264, chromaFormatIdc: 3, bitDepth: 8,
              parameterSets: ["Z/QADJGbKCgzYCIAAAMAAgAAAwBgHihTLA==", "aOvgSREhEA=="],
              picture: "AAADZ2WIhAB3ECjfQ+nSKc6L7ncs8PxrGWlu4MAVh0JzosU556vQCx4D0ABOlj0/9MgdyW/3PR3IzqFhCqMXG2vQM+G8n5VMPkuljSq1h8d0O3"
                + "at+i0GtDJmo39AIx2cWpBTnuqYJKAFvryUnFEVwLD3cwkSA09WAn/uvgUzDTvCxjcG9L/dLVNqLgm4CYPDRODtTX8U5FsrQspacQ8EcoLlfq7C"
                + "hv4y911LBPrPJIRXFpfoq+0VOevhLEhhPFp/BjIzYr2imbyBHwp5iY5FwcKFGxQSKiKewn2i1Xdd+vrine2RJAl2VNC0gx86pdzxjiPAIwlR9r"
                + "9014gTiF+Z0S+Fe3+O/wdvi050d/pFDLSg3XyivZ0J/Ao7DtbyxRB6CXNKSnLwSPnBweTm5T9AXwkNotUjysgeR+DyKjujcmoqNhYg73rZFf6p"
                + "9ROosBK44POaXLQrN0MBDdSwftqbYaqDxMgbwHls/85QyLP1lrCiFCoYdBIuEQ0Zx2k8RYUdWsjBgFj2myBuXfHuDNGHbLPPPE3uBY7oCGh3Cr"
                + "x4weFONGAqBw3kgvBO/MYe9uIcHNMzl7MnUo7254Iyb7mV1UZqq6XzL9MBkgccWEGff+pdT+yuwJ5/BfxbrTOkvPF+d72jGPs9N/BdZQhC1gAL"
                + "nvFQsRn8VYE4Wn8/BiHnA17/S3OAXlGo9tbAcKYQuYwS420oSPFTSWQyzcTCQx2JwfVBSADj6ikNLxP89egprlpxnXENinP9Bqdv6HSXaGtdej"
                + "jF5hRDA7XgcxDmU10acYVPyr1S3nA7c1iy6E5IcrJRmcYBCsjfQny52VaXQlPvs3w2eoTZ8UbYLi4RP36ULeLqwyqX8r/WF+h5R2KxS9dJsj1V"
                + "UEga0nbyjNWm97dYyzKrbqmxDPA+J+ITnBPSADPJF2PYEpXozhLWF9NDLTuPmainYnCXsOZih5df0fbzKvRvCYDmhiw/AlqJQBpaBSX/ltzDII"
                + "XMmqjgqgmMpqZWUhsuACDeRQT4nHzlpw99lhC8hGA2Fq70pRO3NbH7tTgcrk3hM/cPbDsHJMt4GRfY51yZdnoMrZh+fevVKkdOmgoja1wix+6n"
                + "mJ/RwifFpuHPIJg4QV0R9wouDQ8MkaADuEC38hLyl0USgGOwwri14/frDo0W73JmCOM="),
        .init(codec: .h264, chromaFormatIdc: 3, bitDepth: 10,
              parameterSets: ["Z/QADJDZsoKDNgIgAAADACAAAAYB4oUywA==", "aOvgSREhEA=="],
              picture: "AAADv2WIhAB3ECjfQ+nSKc6L7ncs8PxrGWlu4MAVh0JzosU556vQCx4D0ABOlj0/9MgdyW/3PR3IzqFhCwHNOmik1vvu3LzB/TAi4bESf3Ypm2"
                + "es00lYMkMIpMw6tN2a/jLUJaVG+p9ogizKihfvmRJwj0efgmADx3RT0spezOGnXxBX5dCKBZ23rpgeoYYlYCYeF2ubm69zwmXftbmCh04zGSUm"
                + "89ZR4touX1Iyzlo7sp3GGyKhvEJut3MDfeokgPQOLenDV04oR8h6DIJKqArsEdo19jg7aSaoyoJmw48fIEOJ7uUaS6s14p0YoakZ1MTfgV2urG"
                + "zlxR91agXM+DSWrZCxD7yF/teKH85Q43+FpR5X6jvjqweHdwl811s2o6B6zZFLlsCE3yF3wQVjqrdruiJVtXPPnM0JvvQNNUp6yhBtY0XYYObj"
                + "Md8ZzwyVAY1q5NlJ5GgycS7jYIqIR/2ze/a37KAoFJlNUyTG09txfqJV+Pjnv71YD//4fduFB0FU0BPJEFtn1Syk3V287g1O2++4KFc4+kEbvq"
                + "heH3Ediicsa4Kum/d7Au6FBUgiGDwjym0HrEPMdimLSIjMNUVxB/OKoN+R8M4cTyWVyqg67BpZmFixyVBVunzna7jsQk/ENoxOZZHZ5Vz5VtdC"
                + "iUspEvwbMVAQhcTi3urdXYZHPmVfXmiWsgQqIVzRG7V7YGA10PvwnrfFJEwdXZ79y6eFbp+1DJsDJSehwFJsHGoy+MNaQLXAT2bl3MNgvo5FPD"
                + "TzaqzLtoQTik7SxFp8riNgOapjH5uD+3LFwtaPTdMbxJw9QTXVLxb+2Hr8tI6cI0wxyCjD1DFQ+wxRSKlWmfv1K/wvg3wlwJqe4+QofsoP0GLS"
                + "sNS9RWprNQundPko4jlD/yzAIHEEgIch/+RbUiZPjD3DE0WTWeqJ+rih3Dkbnfi5m8iZ3neKbsYxR7l8wn7s13yxslcgI5qqyNnAo/loQv+U/Z"
                + "mx/YloOGVX1DsWQiFCnKSqJaw7PZ3CjVkPkRzaqd142BO1t8J9YRiwiPanBtEhlJfAg8VU0oNDkBHBBWuI9H3niy6ydw+ZpiK5Ouh588Y1EEwx"
                + "QeS5N3KgAxJeDu+kPxGUUKd7V1N/IrzoVuuGlwe21WK3ipuA52iF22vYYwkDCTqYZLm9en/s5vEymUtitTlzDATShY+ilqH3QlgVJNqQrpXn/5"
                + "eMkCIXbqi/Yt2TPVv/SpxccFabLFv/+NYvgYTghgQblQz5SnJKIUs+tyrIGyadFi/q2hFLLUqB"),
        .init(codec: .hevc, chromaFormatIdc: 1, bitDepth: 8,
              parameterSets: ["QAEMAf//AWAAAAMAkAAAAwAAAwA8lZgJ", "QgEBAWAAAAMAkAAAAwAAAwA8oAoIDBZZWaSTK8BaAgAAAwACAAADADAQ", "RAHBcrRiQA=="],
              picture: "AAACVygBrwXWJmqugP7MmBFVaKt/0hXXQQ75PnfhQsMvDJd+P8pCdF9FE/hIbGyA85k+EvsbsXZEE1fux880zpZqM4HI1emL7ud/cghoOIfRn4"
                + "p5w+t7IH9bjvyiHPGwo2Ti2xGkj2+zupdsRjeQZn1jk9QrOvaE2TpyPGhPtnZuYW2QgbcoptNdt42lDE6lh3VtbCIWQ49DFvDXUmH4ocI+1Oub"
                + "QN82G7cqokHsIkEnJZ3769Qd1QoJyFH+7R6nGiHljkH+IwbdeZ/gjxiDd7F4SLQKgVBkGuR60CslhZaCzvyTXGaxVibMwImdGQRLBmCuo2R5+X"
                + "f+TE5Qh3jytwduzv8lmOi8Pr6sDLHv/9nBNAUMLnqiiAt54neTXDZTQHHysd3XW0tJsbBwKdyOiefCvx0hbJoblop/rnvAcAQICAg/////Gi9i"
                + "1aof0oC9kaSilIW+eGfwAkBAEXNhmED/sb77nRaQ/d1Oa8egdP6pKxJs7wASam0RBB1VwVqfwd5EWcVVL9PdsMvDIMgEALnm1/0KLbUO7N2KU4"
                + "2CH1Ob2tJiLmKMPQ4cnal+HyC1l8rB0Jtk2uRwSgSzQRkd/tVGPvl00m6oUv4EuOMvBpu7WkPvCANOXTAzBWJHY7na77AXBCK3Fg+3wkPoWUgv"
                + "vQQqomPt4ekrYdlnVlBEMEaWDgACekL9Z34uBjXhsuhnOpFw20tlgJ+Bs/+fTqCEmz5RDeacBM4AxI54IRDdI7KarcDmi6yjSTjqzDzQU787+5"
                + "LPibZ7OhTb1HGemPdwfA3ZPXqkP49CT+QQ"),
        .init(codec: .hevc, chromaFormatIdc: 1, bitDepth: 10,
              parameterSets: ["QAEMAf//AiAAAAMAkAAAAwAAAwA8lZgJ", "QgEBAiAAAAMAkAAAAwAAAwA8oAoIDBNllZpJMrwFoCAAAAMAIAAAAwMB", "RAHBcrRiQA=="],
              picture: "AAACWCgBrwXWJoKcgP7MmBFVaKt/0hXXQQ75PnfhQsMvDJd+NJNCIodFE/hISssUs/cWVd70awhjvQL9xi1vZkOb3XiMPTL06Q/s/VjJ473oqC"
                + "7SSgvxWC1zVkS+VarKlLZVQrbryAVcxIWB2U98lLKxytwW5eH8Irm92WJm5Sk7crmc5JhN3Jb56oA7fhWJ6j01+gIjRSLVfSnR+MhADgFIqjqQ"
                + "Gf6arsfAR/765kJ8WbYmvOMVDm5xX5zRjXej8WJmtXraQ/56ke75sPkDvx5F91gLl6yr3qO7A32K201vAAfYZNcKrE8ObNxjwNFONOtRyZHNHC"
                + "fZW9ON6LaTWEh2pJTYER5M4vUWAWrBa1/68HWvcJpK0EdGgTrUt7jsM6XfBvsXJTOAEJ431JGOCaSMUaOC5Hrroq/cVqcZfw1w0oYfxuYhSYC1"
                + "J2UAAra99AUxY6o4hOnn/UgznTBMeGKT/hPU1Gym+yer7RqGocStgWr9HVzqjy1UdgkN7xcgjQ+WPLRxmMJzxj29reTeebetsazUVLHvwSCDqZ"
                + "P4ByVj6P4ExP3fBsR7eYq1rxdL3yuFIOUfMfvPuget3kWTlDz09SvmIcZI6n9E2zGN1ArXsu2TL8q8zhbAQF4HiLGEocr3+a4cxkyYLyegk7kN"
                + "gB/rA5L1PyHBh+MmG+EQvQ6go488H/Ct+d8/gf9sO9FXXCllXEdtkqn+T1zh65XwSfsKQo6CbT5yguGKMgvrryZE/KQcMALmFAAKK2cGt1T2a4"
                + "vyeM8sLPGbzqptG9lZdS7zOKr05j/nySA44A=="),
        .init(codec: .hevc, chromaFormatIdc: 2, bitDepth: 8,
              parameterSets: ["QAEMAf//BAgAAAMAnQgAAAMAADyVmAk=", "QgEBBAgAAAMAnQgAAAMAADywCggMFllZpJMrwFoCAAADAAIAAAMAMBA=", "RAHBcrRiQA=="],
              picture: "AAAB9igBrwXWJjZ2gP7MoDxo0J94OSlq1VzOAfhr8B/Rgdz9G4Ekp4xAZh4TozPwV78BeLq6aqW9ufOpqhn1PvE1gUcYt2PMpSjViZwcDIG3XH"
                + "ge5Z2ev//DAK6GVURy6v5ZmZL6N6gmnqbOexnfp7XH88WDVjWOOS2WR3h8862bdxN/G1utFNdFLKLOHhRpN97SYq6Uo7fe4+tFe2GgPBpZMSlJ"
                + "zOqeel/+WmYZljIGns+09UH9pv39RYI0AUAIVHHG4zkz2kYvAaqMNcpc4vi6OBDc33Ym+0uwb/RP9x8iQ7+zZzGY7ZvywBLyOYqY0xKigAQk+6"
                + "3DiyvBo8f3XdS01dCwdGL8oCNEkHhcObAXWdS/+NSivTgl+ifwFReDFOr+UfOIchGAw/t/+v8/oV/SMSidYDtTRfSKatltHYoWSmJaZUQNh1No"
                + "F3LLqk2PS+0B+PQWoBgbQwYJuAFUuldJIbECHR6WR2eAi/JayyXq2RzRDf0Jrwr0u3OJIxf28UnVHk5Q2q9CxfmrM0P92EVchYcLyDINNVihZF"
                + "Oh7bmpiCSNBDwz/RTI4A05CQkjNm0yZ5OayYE7opC2QL6Z4nt+b5+ilrZ/0ZSzjiQAvntEoZTfTHfE3DTDrraGDl+hI0A53AaOHcUp9LzhtkX+"
                + "WNMbOK2VR3q2tYA="),
        .init(codec: .hevc, chromaFormatIdc: 2, bitDepth: 10,
              parameterSets: ["QAEMAf//BAgAAAMAnQgAAAMAADyVmAk=", "QgEBBAgAAAMAnQgAAAMAADywCggME2WVmkkyvAWgIAAAAwAgAAADAwE=", "RAHBcrRiQA=="],
              picture: "AAAB6SgBrwXWJiRygP7MoDxo0J94OSlq1VzOAfhr8B/Rgdz9G4Ekp4xAZh4TozPwV78BeLq6XGBPMOg1vweJPiniBYNu92w4r8LNc7Tl6mXrBa"
                + "uvsaO2PBDlB37d84O3L8b/eSqg5F3oWWmwHXzK34O5WQVysl6+TH30lgrCwL7cSQWmqk9xzXakQ8isvXCZz/uLPfL/pRiNMZXTkz4HV//wK2UO"
                + "T703/zBm+jmUwwRs+otddTEu0BrGkZldAnyRs8GGhHvjh3GSdFSFsXQbLATBl1MQG/1j/SIx5BnUXwPP/TSIKQUb61rOJtCUDGzM4RhtRLN/wj"
                + "/9u6QfvKbMVE37vc/siiX/rr02CwvusHTevC6G7r/2m+lLwsFNej5AxhHH1v4/rGVzB1u8umGczuBepaG5C779w8EShOJzuUVtEB8Ud6nW/Zsp"
                + "ACLXDQzV+F3uKyHpKY/P0DcnfxnoHQRV1XMKPZyCSbtYhDg+9502gGPeUAW4fH4hZGOboz1ZRE3AYoZ67W4vHUcbr7jmT5GXLZZb9+p6gD0Cxj"
                + "wCMjpCe4l+klGhKC92bwA9s2MKpz2iTXpWmZmn/s9bd0FQpWXnyhWvYrJD+Lu20od2+FWl48BdmeVADXE5PSdpX1IzkQnCE+anedlGd/1igA=="),
        .init(codec: .hevc, chromaFormatIdc: 3, bitDepth: 8,
              parameterSets: ["QAEMAf//BAgAAAMAnggAAAMAADyVmAk=", "QgEBBAgAAAMAnggAAAMAADyQAUEBgssrNJJleAtAQAAAAwBAAAAGAg==", "RAHBcoYMRiQ="],
              picture: "AAAB1CgBrwXWI+HK/syYEVfKQMXPSW3GnFIlqk8daxSCwP24swAg7B6Cc2TNjCddWrvoJCSCugkB7at5naSd6zBLN0PVhg1T7HErqIFUlnoXiu"
                + "xKMx97TWktcNRm2NJXIKhtiBZcQOYmSQ3C1zpBhffa86kn1W2v16M5yhWE5PVNxcwOkeP/7AWIzDAjMGX24C08yAIubarlb/Jr2JWHivFCGI7m"
                + "+x9MtVENDCURF1yWtIIoYBNDa8mAFQzh0hq5bSe5sHtH83/0SeWn/MrxFYRSGK6PuoD3GXLSxvcOYxXlq7E5U8j60f+50Iwi6fCxnUWcZ/YX1i"
                + "rveUvUSTbc8+POnM6wzaPc3qH2lhjz+ucQLcvCu3gF7apF4iiQXYH2STeHrtgHeVuVbfNY8hvQkAHIz5CDyxnj4e8F61tPEFGXDop45HgWCoQP"
                + "asQ5Ob+pYUHhKJzyypCsVtW6km1yk2RLazpYjeZ/pRZ1+Hth3CgM3wWr3iKLGK2VxvQzcilKoQAFAh+oT3PyjAC6nj/4dUyYWvSr+uMwLw9BBO"
                + "5DyB7/6iJsWvSAoZgRgbiLajWnXHJ7iPQujo5CWobyvH0D+8PmxpPdKpkSLMdapWBSe79UVBgBsL0RkA=="),
        .init(codec: .hevc, chromaFormatIdc: 3, bitDepth: 10,
              parameterSets: ["QAEMAf//BAgAAAMAnAgAAAMAADyVmAk=", "QgEBBAgAAAMAnAgAAAMAADyQAUEBgmyys0kmV4C0BAAAAwAEAAADAGAg", "RAHBcoYMRiQ="],
              picture: "AAAB2SgBrwXWJgZtgP7MmBFXykDFz0ltxpxSJapRhHB6/vjhUknlvjQBEgu+Cgek4xdJd/UbVc7baMRpYPSKoIM0nBVpoQyR6Z+j8fSc2h0057"
                + "VqwrtMxooVWgMXXL2ndGXKmQEeUMDYnzmmxL+yuskk1ErRTx1Z8tCwsYP6gE/Tcui5a4CijSaJ0MddGpPbPeDXRWPeztmb3vWkikDw13WnqVep"
                + "cBAvaPq/h2y/k6dDBAYL7xJokFLIf1pYW68G2JW6K+WcgFXE8vLSHErq2Y++l7fJPxLgOmhbmUzgN1SLgOBwVDX9bjURcdVtVYl+zUFnLfyq5q"
                + "jvR4Qvgk4JuMVAX/y7uoCY+zK8lGPKbT/AygKGBrlicCgwmFIAAAmyT/DhIbySlPAw/THs5cNiPFUY/P6pZCXAKXHcDCuUF6ThhuMwtnA5anzv"
                + "K9LgeadgSvLhl6klsQh68Mq0G0kKKa115HvARI6SJZ/KndmOaIB3AaoNPjKZw/JoGuns2LisX3Q29O++d0QAE0LXyLVKsvH3+lr4mIPyFL7Unu"
                + "JmypNbQh3dQOmP+okZoYFZHi1sSttdxs/z5mCj3XomkxH5NMVZE+KRAmIwfsJ05w4c/9s9Ox5ZWcRPFB9bpvKA"),
    ]
}
