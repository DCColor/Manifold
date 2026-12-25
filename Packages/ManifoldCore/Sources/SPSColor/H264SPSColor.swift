//
//  H264SPSColor.swift
//  SPSColor
//
//  The H.264 reader: what one H.264 SPS says about colour, from the VUI's `video_signal_type`,
//  per axis (docs/COLOR_MANAGEMENT_FINDINGS.md §6.9, Stage SPS). Returns the shared `SPSColor`.
//  Why it exists, why CoreMedia's reading is not used, and what it does not do: SPSColor.swift.
//

/// The H.264 reader. A namespace: the result is the codec-neutral `SPSColor`.
public enum H264SPSColor {

    // The names the H.264 reader had before decision 4 (§6.10) moved them to `SPSColor`.
    public typealias Reach = SPSColor.Reach
    public static let undeclared = SPSColor.undeclared
    public static func isDeclared(primaries code: Int) -> Bool { SPSColor.isDeclared(primaries: code) }
    public static func isDeclared(transfer code: Int) -> Bool { SPSColor.isDeclared(transfer: code) }
    public static func isDeclared(matrix code: Int) -> Bool { SPSColor.isDeclared(matrix: code) }
    static func unescape<Bytes: Collection>(_ bytes: Bytes) -> [UInt8] where Bytes.Element == UInt8 {
        SPSColor.unescape(bytes)
    }

    // MARK: - Parse

    /// Read `nal` — ONE SPS NAL unit, with its 1-byte NAL header, with NO start code and NO length
    /// prefix (what both access-unit builders store). Never throws.
    public static func parse<Bytes: Collection>(nal: Bytes) -> SPSColor where Bytes.Element == UInt8 {
        // Header + profile_idc + constraint flags + level_idc + at least one bit of the id.
        guard nal.count >= 5, let header = nal.first,
              header & 0x80 == 0,          // forbidden_zero_bit
              header & 0x1F == 7 else {    // nal_unit_type 7 = SPS. A PPS must not parse as one.
            return SPSColor(reach: .notAnSPS)
        }
        guard nal.count <= SPSColor.maximumSPSBytes else { return SPSColor(reach: .malformed) }

        var reader = BitReader(rbsp: SPSColor.unescape(nal.dropFirst()))
        var shape = Shape()
        return readSPS(&reader, &shape)
    }

    // MARK: - The chroma format (§6.10, Stage 3b S2)

    /// `chroma_format_idc` of one SPS NAL (same framing as `parse`): 0 monochrome, 1 4:2:0, 2 4:2:2,
    /// 3 4:4:4. Coded only in the high-profile block; every other profile is 4:2:0 by definition
    /// (§7.4.2.1.1: "When chroma_format_idc is not present, it shall be inferred to be equal to 1").
    /// nil when this is not an SPS or it ends before the field.
    public static func chromaFormatIdc<Bytes: Collection>(nal: Bytes) -> Int? where Bytes.Element == UInt8 {
        guard nal.count >= 5, let header = nal.first, header & 0x80 == 0, header & 0x1F == 7,
              nal.count <= SPSColor.maximumSPSBytes else { return nil }
        var r = BitReader(rbsp: SPSColor.unescape(nal.dropFirst()))
        let profileIdc = r.bits(8)
        _ = r.bits(16)                                  // constraint flags, level_idc
        guard r.ue() <= 31, !r.overrun else { return nil }
        guard Self.highProfiles.contains(profileIdc) else { return 1 }
        let idc = r.ue()
        return r.overrun || idc > 3 ? nil : idc
    }

    /// The `profile_idc` values that code the high-profile block (chroma format, bit depths, scaling).
    static let highProfiles: Set<Int> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]

    // MARK: - seq_parameter_set_data(), H.264 §7.3.2.1.1, up to the colour fields only

    /// The structural fields the walk passes that a slice header needs to be read (`H264Scan`, interlaced
    /// I1). Recorded as the walk goes; nothing about the colour result depends on them.
    struct Shape {
        var spsID = 0
        var separateColourPlane = false
        var log2MaxFrameNum = 4
        var picOrderCntType = 0
        var log2MaxPocLsb = 4
        var frameMbsOnly = true
        var mbAdaptiveFrameField = false
        // What the picture's size and the intra rule need (`SPSPicture.swift`).
        var profileIdc = 0
        var constraintSet3 = false
        var chromaFormatIdc = 1
        var maxNumRefFrames = 0
        var widthInMbs = 0
        var heightInMapUnits = 0
        var crop = [0, 0, 0, 0]                         // left, right, top, bottom, in crop units
    }

    static func readSPS(_ r: inout BitReader, _ shape: inout Shape) -> SPSColor {
        let malformed = SPSColor(reach: .malformed)

        let profileIdc = r.bits(8)
        shape.profileIdc = profileIdc
        shape.constraintSet3 = r.bits(8) & 0x10 != 0    // constraint_set0..5_flag + reserved_zero_2bits
        _ = r.bits(8)                                   // level_idc
        shape.spsID = r.ue()
        guard shape.spsID <= 31 else { return malformed }    // seq_parameter_set_id

        // The high-profile block, present ONLY for these profile_idc values. The most commonly
        // botched part of SPS parsing: getting the list wrong shifts everything after it.
        if highProfiles.contains(profileIdc) {
            let chromaFormatIdc = r.ue()
            guard chromaFormatIdc <= 3 else { return malformed }
            shape.chromaFormatIdc = chromaFormatIdc
            if chromaFormatIdc == 3 { shape.separateColourPlane = r.bit() == 1 }   // separate_colour_plane_flag
            guard r.ue() <= 6, r.ue() <= 6 else { return malformed }   // bit_depth_luma/chroma_minus8
            _ = r.bit()                                 // qpprime_y_zero_transform_bypass_flag
            if r.bit() == 1 {                           // seq_scaling_matrix_present_flag
                let lists = chromaFormatIdc != 3 ? 8 : 12
                for i in 0..<lists where r.bit() == 1 { // seq_scaling_list_present_flag[i]
                    guard skipScalingList(&r, size: i < 6 ? 16 : 64) else { return malformed }
                }
            }
        }

        shape.log2MaxFrameNum = r.ue() + 4              // log2_max_frame_num_minus4
        guard shape.log2MaxFrameNum <= 16 else { return malformed }
        shape.picOrderCntType = r.ue()
        switch shape.picOrderCntType {                  // pic_order_cnt_type
        case 0:
            shape.log2MaxPocLsb = r.ue() + 4            // log2_max_pic_order_cnt_lsb_minus4
            guard shape.log2MaxPocLsb <= 16 else { return malformed }
        case 1:
            _ = r.bit()                                 // delta_pic_order_always_zero_flag
            _ = r.se()                                  // offset_for_non_ref_pic
            _ = r.se()                                  // offset_for_top_to_bottom_field
            let cycle = r.ue()                          // num_ref_frames_in_pic_order_cnt_cycle
            guard cycle <= 255 else { return malformed }
            for _ in 0..<cycle { _ = r.se() }           // offset_for_ref_frame[i]
        case 2:
            break
        default:
            return malformed
        }

        shape.maxNumRefFrames = r.ue()                  // max_num_ref_frames
        _ = r.bit()                                     // gaps_in_frame_num_value_allowed_flag
        shape.widthInMbs = r.ue() + 1                   // pic_width_in_mbs_minus1
        shape.heightInMapUnits = r.ue() + 1             // pic_height_in_map_units_minus1
        shape.frameMbsOnly = r.bit() == 1               // frame_mbs_only_flag
        if !shape.frameMbsOnly { shape.mbAdaptiveFrameField = r.bit() == 1 }   // mb_adaptive_frame_field_flag
        _ = r.bit()                                     // direct_8x8_inference_flag
        if r.bit() == 1 {                               // frame_cropping_flag
            for i in 0..<4 { shape.crop[i] = r.ue() }   // left, right, top, bottom offsets
        }

        // ── vui_parameters(), H.264 §E.1.1 — optional, and absent is common ────────────────
        let vuiPresent = r.bit()
        guard !r.overrun else { return malformed }
        guard vuiPresent == 1 else { return SPSColor(reach: .noVUI) }

        if r.bit() == 1 {                               // aspect_ratio_info_present_flag
            if r.bits(8) == 255 {                       // aspect_ratio_idc == Extended_SAR
                _ = r.bits(16)                          // sar_width
                _ = r.bits(16)                          // sar_height
            }
        }
        if r.bit() == 1 { _ = r.bit() }                 // overscan_info_present → overscan_appropriate
        return SPSColor.readVideoSignalType(&r)         // video_signal_type() to matrix_coefficients
    }

    /// H.264 §7.3.2.1.1.1 scaling_list(). Its length depends on its own contents, so it is walked.
    /// Returns false if a delta is outside the standard's −128…127.
    private static func skipScalingList(_ r: inout BitReader, size: Int) -> Bool {
        var lastScale = 8, nextScale = 8
        for _ in 0..<size where !r.overrun {
            if nextScale != 0 {
                let delta = r.se()                      // delta_scale
                guard (-128...127).contains(delta) else { return false }
                nextScale = (lastScale + delta + 256) % 256
            }
            lastScale = nextScale == 0 ? lastScale : nextScale
        }
        return !r.overrun
    }
}
