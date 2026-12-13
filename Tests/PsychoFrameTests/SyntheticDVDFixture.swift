import Foundation

/// Generates a genuine, spec-valid DVD-Video `VIDEO_TS` directory using system `ffmpeg` for
/// MPEG-2 interlaced/RFF video and AC-3 audio, plus valid DVD-Video NAV (PCI+DSI) packs,
/// VobSub SPU packets, custom 16-color PGC CLUT palettes, and IFO/BUP tables.
///
/// Layout produced:
/// - **Title 1** (VTS 1, TTN 1, PGC 1): NTSC 720x480, 4:3, 29.97 fps, interlaced TFF + RFF flags,
///   2 chapters / 2 cells split across TWO VOB files (`VTS_01_1.VOB` + `VTS_01_2.VOB`) with a
///   genuine mid-title PTS reset at Chapter 2 (VOB ID 2), 2 AC-3 audio tracks (`ja`, `en`), and
///   1 VobSub subtitle track (`en`) using a vivid-red custom CLUT entry (`palette[1]`).
/// - **Title 2** (VTS 1, TTN 2, PGC 2): Multi-PGC episodic title sharing `VTS_01_0.IFO`, 1 chapter
///   (~1.5 s), filtering to 1 active audio track (`ja` only) via `audio_control`.
/// - **Title 3** (VTS 2, TTN 1, PGC 1): PAL 720x576, 16:9, 25 fps, 2 chapters (2.0 s total),
///   1 AC-3 audio track (`ja`), 1 forced VobSub subtitle track (`en`, `code_extension = 9`).
/// - **Title 4** (VTS 2, TTN 2, PGC 2): Zero-duration stub title (`isStub == true`).
final class SyntheticDVDFixture: Sendable {
    let rootDirectory: URL
    let discRootURL: URL
    let videoTSURL: URL

    /// Vivid red in DVD YUV CLUT format (`0x00_YY_Cr_Cb`: Y=81, Cr=240, Cb=90 -> RGB ~ (255, 0, 0)).
    static let vividRedYUVCLUT: UInt32 = 0x0051_F05A
    static let blackYUVCLUT: UInt32 = 0x0010_8080
    static let whiteYUVCLUT: UInt32 = 0x00EB_8080

    private static let sectorSize = 2_048

    private struct BuiltVOBU {
        let sectorOffset: UInt32
        let startPTS: UInt32
        let endPTS: UInt32
        let data: Data
    }

    private struct BuiltCell {
        let vobID: UInt16
        let cellID: UInt8
        let firstSector: UInt32
        let lastVOBUStartSector: UInt32
        let lastSector: UInt32
        let durationTicks90k: Int64
        let isPAL: Bool
        let vobuStartSectors: [UInt32]
        let rawData: Data
    }

    private struct VTSAudioSpec {
        let langCode: String
        let channels: Int
    }

    private struct VTSSubpSpec {
        let langCode: String
        let isForced: Bool
    }

    private struct PGCSpec {
        let cells: [BuiltCell]
        let programStartCells: [UInt8]
        let activeAudioIndices: [Int]
        let activeSubpIndices: [Int]
        let palette: [UInt32]
        let isStub: Bool
    }

    private struct VTSSpec {
        let number: Int
        let isPAL: Bool
        let isWidescreen: Bool
        let audioTracks: [VTSAudioSpec]
        let subpTracks: [VTSSubpSpec]
        let pgcs: [PGCSpec]
        let titlePGCMapping: [(pgcn: UInt16, programCount: Int)]
        let cells: [BuiltCell]
        let splitAfterFirstCell: Bool
    }

    private let multiPackVobSub: Bool

    init(discName: String = "ANIME_TEST_DISC", multiPackVobSub: Bool = false) async throws {
        self.multiPackVobSub = multiPackVobSub
        rootDirectory = URL.temporaryDirectory.appending(
            path: "psycho-frame-dvd-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        discRootURL = rootDirectory.appending(path: discName, directoryHint: .isDirectory)
        videoTSURL = discRootURL.appending(path: "VIDEO_TS", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: videoTSURL, withIntermediateDirectories: true)

        do {
            try await buildDisc()
        } catch {
            try? FileManager.default.removeItem(at: rootDirectory)
            throw error
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: rootDirectory)
    }

    /// Creates a flat directory copy directly containing `.IFO`, `.BUP`, and `.VOB` (no `VIDEO_TS/` subfolder).
    func makeFlatLayoutCopy() throws -> URL {
        let flat = rootDirectory.appending(path: "FlatDVD-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: flat, withIntermediateDirectories: true)
        let files = try FileManager.default.contentsOfDirectory(at: videoTSURL, includingPropertiesForKeys: nil)
        for file in files {
            try FileManager.default.copyItem(at: file, to: flat.appending(path: file.lastPathComponent))
        }
        return flat
    }

    /// Creates a copy of the disc whose `VTS_01_1.VOB` media PES headers have `PES_scrambling_control`
    /// bits (`0x30`) set, simulating a CSS-encrypted commercial DVD without `libdvdcss`.
    func makeCSSEncryptedCopy() throws -> URL {
        let encryptedRoot = rootDirectory.appending(path: "EncryptedDVD-\(UUID().uuidString)", directoryHint: .isDirectory)
        let encryptedVideoTS = encryptedRoot.appending(path: "VIDEO_TS", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: encryptedVideoTS, withIntermediateDirectories: true)
        let files = try FileManager.default.contentsOfDirectory(at: videoTSURL, includingPropertiesForKeys: nil)
        for file in files {
            let dst = encryptedVideoTS.appending(path: file.lastPathComponent)
            try FileManager.default.copyItem(at: file, to: dst)
        }
        let vob1 = encryptedVideoTS.appending(path: "VTS_01_1.VOB")
        var bytes = try Data(contentsOf: vob1)
        let sectorCount = bytes.count / Self.sectorSize
        for sector in 0..<sectorCount {
            let base = sector * Self.sectorSize
            guard bytes[base] == 0x00, bytes[base + 1] == 0x00, bytes[base + 2] == 0x01, bytes[base + 3] == 0xBA else {
                continue
            }
            let stuffing = Int(bytes[base + 13] & 0x07)
            let pes = base + 14 + stuffing
            guard pes + 7 <= base + Self.sectorSize else { continue }
            guard bytes[pes] == 0x00, bytes[pes + 1] == 0x00, bytes[pes + 2] == 0x01 else { continue }
            let streamID = bytes[pes + 3]
            if streamID == 0xBF || streamID == 0xBE || streamID == 0xBB { continue }
            if (bytes[pes + 6] & 0xC0) == 0x80 {
                bytes[pes + 6] |= 0x30
            }
        }
        try bytes.write(to: vob1, options: .atomic)
        return encryptedRoot
    }

    // MARK: - Disc Construction

    private func buildDisc() async throws {
        let workDir = rootDirectory.appending(path: "work", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        // Encode 2 NTSC interlaced cells with 2 AC-3 audio tracks each, and 2 PAL interlaced cells.
        async let ntscCell1Raw = encodeCellMPEGPS(
            in: workDir, name: "ntsc_c1.vob",
            width: 720, height: 480, isPAL: false, isWidescreen: false,
            durationSec: 1.5, audioTracks: 2, injectRFF: true, toneHz: 440, color: "blue"
        )
        async let ntscCell2Raw = encodeCellMPEGPS(
            in: workDir, name: "ntsc_c2.vob",
            width: 720, height: 480, isPAL: false, isWidescreen: false,
            durationSec: 1.5, audioTracks: 2, injectRFF: true, toneHz: 660, color: "green"
        )
        async let palCell1Raw = encodeCellMPEGPS(
            in: workDir, name: "pal_c1.vob",
            width: 720, height: 576, isPAL: true, isWidescreen: true,
            durationSec: 1.0, audioTracks: 1, injectRFF: false, toneHz: 520, color: "red"
        )
        async let palCell2Raw = encodeCellMPEGPS(
            in: workDir, name: "pal_c2.vob",
            width: 720, height: 576, isPAL: true, isWidescreen: true,
            durationSec: 1.0, audioTracks: 1, injectRFF: false, toneHz: 780, color: "yellow"
        )

        let (rawN1, rawN2, rawP1, rawP2) = try await (ntscCell1Raw, ntscCell2Raw, palCell1Raw, palCell2Raw)

        // Build VTS 1 cells: Cell 1 (VOB ID 1, with red VobSub SPU) + Cell 2 (VOB ID 2, PTS reset!).
        let vts1Cell1 = buildDVDCell(
            from: rawN1, startSector: 0, vobID: 1, cellID: 1,
            isPAL: false, injectVobSub: true
        )
        let vts1Cell2 = buildDVDCell(
            from: rawN2, startSector: vts1Cell1.lastSector + 1, vobID: 2, cellID: 1,
            isPAL: false, injectVobSub: multiPackVobSub
        )

        var clut = [UInt32](repeating: Self.blackYUVCLUT, count: 16)
        clut[0] = Self.blackYUVCLUT
        clut[1] = Self.vividRedYUVCLUT
        clut[2] = Self.whiteYUVCLUT

        let vts1 = VTSSpec(
            number: 1,
            isPAL: false,
            isWidescreen: false,
            audioTracks: [
                VTSAudioSpec(langCode: "ja", channels: 2),
                VTSAudioSpec(langCode: "en", channels: 2),
            ],
            subpTracks: [
                VTSSubpSpec(langCode: "en", isForced: false),
            ],
            pgcs: [
                // PGC 1 (Title 1): 2 chapters across Cell 1 (VTS_01_1.VOB) and Cell 2 (VTS_01_2.VOB).
                PGCSpec(
                    cells: [vts1Cell1, vts1Cell2],
                    programStartCells: [1, 2],
                    activeAudioIndices: [0, 1],
                    activeSubpIndices: [0],
                    palette: clut,
                    isStub: false
                ),
                // PGC 2 (Title 2): Multi-PGC episodic title sharing VTS_01_0.IFO, 1 chapter, ja audio only.
                PGCSpec(
                    cells: [vts1Cell1],
                    programStartCells: [1],
                    activeAudioIndices: [0],
                    activeSubpIndices: [0],
                    palette: clut,
                    isStub: false
                ),
            ],
            titlePGCMapping: [
                (pgcn: 1, programCount: 2),
                (pgcn: 2, programCount: 1),
            ],
            cells: [vts1Cell1, vts1Cell2],
            splitAfterFirstCell: true
        )

        // Build VTS 2 cells: PAL 16:9 2-chapter Title 3 + stub Title 4.
        let vts2Cell1 = buildDVDCell(
            from: rawP1, startSector: 0, vobID: 1, cellID: 1,
            isPAL: true, injectVobSub: false
        )
        let vts2Cell2 = buildDVDCell(
            from: rawP2, startSector: vts2Cell1.lastSector + 1, vobID: 1, cellID: 2,
            isPAL: true, injectVobSub: false
        )

        let vts2 = VTSSpec(
            number: 2,
            isPAL: true,
            isWidescreen: true,
            audioTracks: [
                VTSAudioSpec(langCode: "ja", channels: 2),
            ],
            subpTracks: [
                VTSSubpSpec(langCode: "en", isForced: true),
            ],
            pgcs: [
                // PGC 1 (Title 3): PAL 16:9, 2 chapters.
                PGCSpec(
                    cells: [vts2Cell1, vts2Cell2],
                    programStartCells: [1, 2],
                    activeAudioIndices: [0],
                    activeSubpIndices: [0],
                    palette: clut,
                    isStub: false
                ),
                // PGC 2 (Title 4): Zero-duration stub title.
                PGCSpec(
                    cells: [],
                    programStartCells: [],
                    activeAudioIndices: [],
                    activeSubpIndices: [],
                    palette: clut,
                    isStub: true
                ),
            ],
            titlePGCMapping: [
                (pgcn: 1, programCount: 2),
                (pgcn: 2, programCount: 1),
            ],
            cells: [vts2Cell1, vts2Cell2],
            splitAfterFirstCell: false
        )

        let vts1SectorCount = try writeVTS(vts1)
        let vts2SectorCount = try writeVTS(vts2)
        try writeVMG(vtsList: [(vts1, vts1SectorCount), (vts2, vts2SectorCount)])
    }

    // MARK: - FFmpeg Cell Encoding & RFF Flag Injection

    @concurrent
    private func encodeCellMPEGPS(
        in workDir: URL,
        name: String,
        width: Int,
        height: Int,
        isPAL: Bool,
        isWidescreen: Bool,
        durationSec: Double,
        audioTracks: Int,
        injectRFF: Bool,
        toneHz: Int,
        color: String
    ) async throws -> Data {
        let rate = isPAL ? "25" : "30000/1001"
        let fieldRate = isPAL ? "50" : "60000/1001"
        let aspect = isWidescreen ? "16:9" : "4:3"
        let primaries = isPAL ? "bt470bg" : "smpte170m"
        let matrix = isPAL ? "bt470bg" : "smpte170m"
        let dur = String(format: "%.3f", durationSec)

        var args: [String] = [
            "-loglevel", "error", "-nostdin", "-y", "-filter_threads", "1",
            "-f", "lavfi", "-i",
            "color=c=\(color):s=\(width)x\(height):r=\(fieldRate):d=\(dur),"
                + "geq=lum='if(mod(N,2),200,48)':cb=128:cr=128,"
                + "tinterlace=mode=interleave_top,"
                + "setparams=field_mode=tff:color_primaries=\(primaries):color_trc=smpte170m:colorspace=\(matrix):range=limited",
            "-f", "lavfi", "-i", "sine=frequency=\(toneHz):sample_rate=48000:duration=\(dur)",
        ]
        if audioTracks >= 2 {
            args += ["-f", "lavfi", "-i", "sine=frequency=\(toneHz + 220):sample_rate=48000:duration=\(dur)"]
        }
        args += ["-map", "0:v", "-map", "1:a"]
        if audioTracks >= 2 {
            args += ["-map", "2:a"]
        }
        args += [
            "-c:v", "mpeg2video",
            "-r", rate,
            "-aspect", aspect,
            "-g", isPAL ? "12" : "15",
            "-bf", "2",
            "-flags", "+ilme+ildct",
            "-field_order", "tt",
            "-b:v", "2200k",
            "-maxrate", "6000k",
            "-minrate", "0",
            "-bufsize", "1835k",
            "-packetsize", "2048",
            "-muxrate", "10080000",
            "-color_range", "tv",
            "-color_primaries", primaries,
            "-color_trc", "smpte170m",
            "-colorspace", matrix,
            "-c:a", "ac3",
            "-ar", "48000",
            "-ac", "2",
            "-b:a", "192k",
            "-threads", "1",
            "-f", "vob",
            name,
        ]

        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["ffmpeg"] + args
        process.currentDirectoryURL = workDir
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "SyntheticDVDFixture",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "ffmpeg VOB generation failed with status \(process.terminationStatus)"]
            )
        }

        var data = try Data(contentsOf: workDir.appending(path: name))
        if injectRFF {
            Self.injectMPEG2RepeatFirstField(&data)
        }
        return data
    }

    /// Sets `repeat_first_field = 1` and `progressive_frame = 1` (standard MPEG-2 3:2 soft-telecine
    /// hybrid pattern) on alternating Picture Coding Extension headers (`00 00 01 B5 8x ...`, byte +7
    /// bit 1 and byte +8 bit 7) so the stream preserves both hard-interlaced 480i frames and genuine
    /// `repeat_pict == 1` RFF flags.
    private static func injectMPEG2RepeatFirstField(_ data: inout Data) {
        let count = data.count
        guard count >= 10 else { return }
        var pictureIndex = 0
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var i = 0
            while i + 9 < count {
                if ptr[i] == 0x00, ptr[i + 1] == 0x00, ptr[i + 2] == 0x01, ptr[i + 3] == 0xB5,
                   (ptr[i + 4] & 0xF0) == 0x80,
                   (ptr[i + 6] & 0x03) == 0x03 {
                    if pictureIndex % 2 == 1 {
                        ptr[i + 7] |= 0x02 // repeat_first_field = 1
                        ptr[i + 8] |= 0x80 // progressive_frame = 1 (required by ISO 13818-2 for repeat_pict = 1)
                    }
                    pictureIndex += 1
                    i += 9
                    continue
                }
                i += 1
            }
        }
    }

    // MARK: - VOBU Wrapping (NAV PCI+DSI Packs & VobSub SPU Injection)

    private func buildDVDCell(
        from rawVOB: Data,
        startSector: UInt32,
        vobID: UInt16,
        cellID: UInt8,
        isPAL: Bool,
        injectVobSub: Bool
    ) -> BuiltCell {
        let packCount = rawVOB.count / Self.sectorSize
        var packs: [Data] = []
        packs.reserveCapacity(packCount)
        for p in 0..<packCount {
            let range = (p * Self.sectorSize)..<((p + 1) * Self.sectorSize)
            packs.append(Data(rawVOB[range]))
        }

        // Split packs into VOBUs at each video pack carrying a sequence header (00 00 01 B3).
        var vobuStarts: [Int] = []
        for idx in 0..<packs.count {
            if Self.packContainsVideoSequenceHeader(packs[idx]) {
                vobuStarts.append(idx)
            }
        }
        if vobuStarts.isEmpty {
            vobuStarts = [0]
        } else if vobuStarts[0] != 0 {
            vobuStarts[0] = 0
        }

        struct RawVOBU {
            var packs: [Data]
            let startPTS: UInt32
        }

        var rawVOBUs: [RawVOBU] = []
        for v in 0..<vobuStarts.count {
            let begin = vobuStarts[v]
            let end = (v + 1 < vobuStarts.count) ? vobuStarts[v + 1] : packs.count
            var slice = Array(packs[begin..<end])
            let pts = Self.firstVideoPTS(in: slice) ?? UInt32(45_000 + v * 45_000)
            if v == 0, injectVobSub {
                // Append after VOBU 0's first keyframe packs so FFmpeg's dvdvideo demuxer has
                // already locked onto the initial video keyframe (`play_started == 1`) before
                // seeing the Private Stream 1 subpicture packet.
                if multiPackVobSub {
                    let spu = Self.makeMultiPackVobSubSPUPayload()
                    let packs = Self.makeVobSubPESPackets(from: spu, pts90k: UInt64(pts) + 9_000, scr90k: UInt64(pts))
                    slice.append(contentsOf: packs)
                } else {
                    let spuPack = Self.makeVobSubSPUPack(pts90k: UInt64(pts) + 9_000, scr90k: UInt64(pts))
                    slice.append(spuPack)
                }
            }
            rawVOBUs.append(RawVOBU(packs: slice, startPTS: pts))
        }

        let gopDuration: UInt32 = isPAL ? 43_200 : 45_045
        let firstPTS = rawVOBUs.first?.startPTS ?? 45_000
        var vobuSectors: [UInt32] = []
        var cursor = startSector
        for vobu in rawVOBUs {
            vobuSectors.append(cursor)
            cursor += UInt32(1 + vobu.packs.count)
        }

        var cellBytes = Data()
        cellBytes.reserveCapacity(Int(cursor - startSector) * Self.sectorSize)
        var totalDuration: Int64 = 0

        for idx in 0..<rawVOBUs.count {
            let vobu = rawVOBUs[idx]
            let lbn = vobuSectors[idx]
            let sPTM = vobu.startPTS
            let ePTM: UInt32 = (idx + 1 < rawVOBUs.count && rawVOBUs[idx + 1].startPTS > sPTM)
                ? rawVOBUs[idx + 1].startPTS
                : (sPTM + gopDuration)
            let elapsedTicks = Int64(sPTM) - Int64(firstPTS)
            totalDuration = Int64(ePTM) - Int64(firstPTS)

            let nextVOBU: UInt32 = (idx + 1 < rawVOBUs.count)
                ? (0x8000_0000 | (vobuSectors[idx + 1] - lbn))
                : 0x3FFF_FFFF
            let prevVOBU: UInt32 = (idx > 0)
                ? (0x8000_0000 | (lbn - vobuSectors[idx - 1]))
                : 0x3FFF_FFFF

            let navPack = Self.makeNAVPack(
                lbn: lbn,
                vobuEA: UInt32(vobu.packs.count),
                startPTM: sPTM,
                endPTM: ePTM,
                elapsedTicks90k: max(0, elapsedTicks),
                isPAL: isPAL,
                vobID: vobID,
                cellID: cellID,
                nextVOBU: nextVOBU,
                prevVOBU: prevVOBU
            )
            cellBytes.append(navPack)
            for pack in vobu.packs {
                cellBytes.append(pack)
            }
        }

        let lastSector = cursor - 1
        let lastVOBU = vobuSectors.last ?? startSector
        // Ensure >= 1 s duration in BCD so dvdvideo trim=1 treats every real cell as promising.
        let roundedDuration = max(90_000, totalDuration)
        return BuiltCell(
            vobID: vobID,
            cellID: cellID,
            firstSector: startSector,
            lastVOBUStartSector: lastVOBU,
            lastSector: lastSector,
            durationTicks90k: roundedDuration,
            isPAL: isPAL,
            vobuStartSectors: vobuSectors,
            rawData: cellBytes
        )
    }

    private static func packContainsVideoSequenceHeader(_ pack: Data) -> Bool {
        guard pack.count >= 28 else { return false }
        let stuffing = Int(pack[13] & 0x07)
        var pes = 14 + stuffing
        if pes + 6 <= pack.count, pack[pes] == 0x00, pack[pes + 1] == 0x00, pack[pes + 2] == 0x01, pack[pes + 3] == 0xBB {
            let sysLen = (Int(pack[pes + 4]) << 8) | Int(pack[pes + 5])
            pes += 6 + sysLen
        }
        guard pes + 9 <= pack.count,
              pack[pes] == 0x00, pack[pes + 1] == 0x00, pack[pes + 2] == 0x01, pack[pes + 3] == 0xE0 else {
            return false
        }
        let headerDataLen = Int(pack[pes + 8])
        let payloadStart = pes + 9 + headerDataLen
        guard payloadStart + 4 <= pack.count else { return false }
        for i in payloadStart..<(pack.count - 3) {
            if pack[i] == 0x00, pack[i + 1] == 0x00, pack[i + 2] == 0x01, pack[i + 3] == 0xB3 {
                return true
            }
        }
        return false
    }

    private static func firstVideoPTS(in packs: [Data]) -> UInt32? {
        for pack in packs {
            guard pack.count >= 28 else { continue }
            let stuffing = Int(pack[13] & 0x07)
            var pes = 14 + stuffing
            if pes + 6 <= pack.count, pack[pes] == 0x00, pack[pes + 1] == 0x00, pack[pes + 2] == 0x01, pack[pes + 3] == 0xBB {
                let sysLen = (Int(pack[pes + 4]) << 8) | Int(pack[pes + 5])
                pes += 6 + sysLen
            }
            guard pes + 14 <= pack.count,
                  pack[pes] == 0x00, pack[pes + 1] == 0x00, pack[pes + 2] == 0x01, pack[pes + 3] == 0xE0 else {
                continue
            }
            let ptsDtsFlags = pack[pes + 7] & 0xC0
            guard ptsDtsFlags == 0x80 || ptsDtsFlags == 0xC0 else { continue }
            let p = pes + 9
            let b0 = UInt64((pack[p] >> 1) & 0x07)
            let b1 = UInt64(pack[p + 1])
            let b2 = UInt64((pack[p + 2] >> 1) & 0x7F)
            let b3 = UInt64(pack[p + 3])
            let b4 = UInt64((pack[p + 4] >> 1) & 0x7F)
            let pts = (b0 << 30) | (b1 << 22) | (b2 << 15) | (b3 << 7) | b4
            return UInt32(pts & 0xFFFF_FFFF)
        }
        return nil
    }

    /// Constructs a 2048-byte DVD-Video NAV pack (Pack Header + System Header + PCI + DSI).
    private static func makeNAVPack(
        lbn: UInt32,
        vobuEA: UInt32,
        startPTM: UInt32,
        endPTM: UInt32,
        elapsedTicks90k: Int64,
        isPAL: Bool,
        vobID: UInt16,
        cellID: UInt8,
        nextVOBU: UInt32,
        prevVOBU: UInt32
    ) -> Data {
        var buf = Data(count: Self.sectorSize)
        // MPEG-2 Pack header (14 bytes)
        buf[0] = 0x00; buf[1] = 0x00; buf[2] = 0x01; buf[3] = 0xBA
        writeSCR(UInt64(startPTM), into: &buf, at: 4)
        buf[10] = 0x01; buf[11] = 0x89; buf[12] = 0xC3; buf[13] = 0xF8

        // System header (24 bytes at offset 14..37)
        let sysHeader: [UInt8] = [
            0x00, 0x00, 0x01, 0xBB, 0x00, 0x12,
            0x80, 0xC4, 0xE1, 0x04, 0xE1, 0x7F,
            0xB9, 0xE0, 0xE8, 0xB8, 0xC0, 0x20,
            0xBD, 0xE0, 0x3A, 0xBF, 0xE0, 0x02,
        ]
        buf.replaceSubrange(14..<38, with: sysHeader)

        // PCI PES header (7 bytes at offset 38..44) -> PCI payload starts at byte 45
        buf.replaceSubrange(38..<45, with: [0x00, 0x00, 0x01, 0xBF, 0x03, 0xD4, 0x00])
        let pci = 45
        writeBE32(lbn, into: &buf, at: pci + 0)
        writeBE32(startPTM, into: &buf, at: pci + 12)
        writeBE32(endPTM, into: &buf, at: pci + 16)
        writeDVDTime(ticks90k: elapsedTicks90k, isPAL: isPAL, into: &buf, at: pci + 24)

        // DSI PES header (7 bytes at offset 1024..1030) -> DSI payload starts at byte 1031
        buf.replaceSubrange(1024..<1031, with: [0x00, 0x00, 0x01, 0xBF, 0x03, 0xFA, 0x01])
        let dsi = 1031
        writeBE32(startPTM, into: &buf, at: dsi + 0)       // nv_pck_scr
        writeBE32(lbn, into: &buf, at: dsi + 4)            // nv_pck_lbn
        writeBE32(vobuEA, into: &buf, at: dsi + 8)         // vobu_ea
        writeBE32(vobuEA, into: &buf, at: dsi + 12)        // vobu_1stref_ea
        writeBE16(vobID, into: &buf, at: dsi + 24)         // vobu_vob_idn
        buf[dsi + 26] = 0x00                               // zero1
        buf[dsi + 27] = cellID                             // vobu_c_idn
        writeDVDTime(ticks90k: elapsedTicks90k, isPAL: isPAL, into: &buf, at: dsi + 28)

        // VOBU_SRI starts at dsi + 234 (42 uint32 entries)
        let sri = dsi + 234
        for idx in 0..<42 {
            writeBE32(0x3FFF_FFFF, into: &buf, at: sri + idx * 4)
        }
        writeBE32(nextVOBU, into: &buf, at: sri + 20 * 4)  // next_vobu
        writeBE32(prevVOBU, into: &buf, at: sri + 21 * 4)  // prev_vobu

        // SYNCI audio sync offsets default to 0xFFFF (absent)
        let synci = dsi + 402
        for idx in 0..<8 {
            writeBE16(0xFFFF, into: &buf, at: synci + idx * 2)
        }
        return buf
    }

    /// Constructs a 2048-byte DVD MPEG-PS pack carrying a valid RLE-encoded VobSub (`0x20`) SPU
    /// painting a solid 160x32 rectangle using color index `1` (`PGC.palette[1]` = vivid red).
    private static func makeVobSubSPUPack(pts90k: UInt64, scr90k: UInt64) -> Data {
        // 32 rows total: 16 top-field lines + 16 bottom-field lines.
        // Each line is 2 bytes `0x00, 0x01` (DVD SPU RLE: fill to end of line with color 1).
        let topFieldOffset = 4
        let fieldBytes = 16 * 2
        let botFieldOffset = topFieldOffset + fieldBytes
        let dcsqtOffset = botFieldOffset + fieldBytes

        // Display area: x = 100...259 (160 px wide), y = 340...371 (32 px tall)
        let x1 = 100, x2 = 259, y1 = 340, y2 = 371
        let dcsq0Size = 2 + 2 + 3 + 3 + 7 + 5 + 1 + 1 // 24 bytes
        let dcsq1Offset = dcsqtOffset + dcsq0Size
        let dcsq1Size = 2 + 2 + 1 + 1 // 6 bytes
        let spuTotalSize = dcsq1Offset + dcsq1Size

        var spu = Data(count: spuTotalSize)
        writeBE16(UInt16(spuTotalSize), into: &spu, at: 0)
        writeBE16(UInt16(dcsqtOffset), into: &spu, at: 2)
        for row in 0..<16 {
            spu[topFieldOffset + row * 2] = 0x00
            spu[topFieldOffset + row * 2 + 1] = 0x01
            spu[botFieldOffset + row * 2] = 0x00
            spu[botFieldOffset + row * 2 + 1] = 0x01
        }

        // DCSQ #0: start display immediately with color 1 -> palette[1] at 100% alpha (0xF).
        var p = dcsqtOffset
        writeBE16(0, into: &spu, at: p); p += 2                       // stm = 0
        writeBE16(UInt16(dcsq1Offset), into: &spu, at: p); p += 2     // next DCSQ
        spu[p] = 0x03; spu[p + 1] = 0x21; spu[p + 2] = 0x10; p += 3   // SET_COLOR: e2=2, e1=1, p=1, b=0
        spu[p] = 0x04; spu[p + 1] = 0xFF; spu[p + 2] = 0xF0; p += 3   // SET_CONTR: e2=15, e1=15, p=15, b=0
        spu[p] = 0x05                                                  // SET_DAREA
        spu[p + 1] = UInt8((x1 >> 4) & 0xFF)
        spu[p + 2] = UInt8(((x1 & 0x0F) << 4) | ((x2 >> 8) & 0x0F))
        spu[p + 3] = UInt8(x2 & 0xFF)
        spu[p + 4] = UInt8((y1 >> 4) & 0xFF)
        spu[p + 5] = UInt8(((y1 & 0x0F) << 4) | ((y2 >> 8) & 0x0F))
        spu[p + 6] = UInt8(y2 & 0xFF)
        p += 7
        spu[p] = 0x06                                                  // SET_DSPXA
        writeBE16(UInt16(topFieldOffset), into: &spu, at: p + 1)
        writeBE16(UInt16(botFieldOffset), into: &spu, at: p + 3)
        p += 5
        spu[p] = 0x01; p += 1                                          // STA_DSP
        spu[p] = 0xFF; p += 1                                          // CMD_END

        // DCSQ #1: stop display after ~1.4 seconds (stm = 120 * 1024 / 90000 s).
        writeBE16(120, into: &spu, at: p); p += 2
        writeBE16(UInt16(dcsq1Offset), into: &spu, at: p); p += 2      // points to self = last DCSQ
        spu[p] = 0x02; p += 1                                          // STP_DSP
        spu[p] = 0xFF                                                  // CMD_END

        var pack = Data(count: Self.sectorSize)
        pack[0] = 0x00; pack[1] = 0x00; pack[2] = 0x01; pack[3] = 0xBA
        writeSCR(scr90k, into: &pack, at: 4)
        pack[10] = 0x01; pack[11] = 0x89; pack[12] = 0xC3; pack[13] = 0xF8

        // Private Stream 1 PES header: 3 header flags + 5 PTS + 1 substream ID + SPU payload
        let pesLen = 3 + 5 + 1 + spu.count
        var q = 14
        pack[q] = 0x00; pack[q + 1] = 0x00; pack[q + 2] = 0x01; pack[q + 3] = 0xBD
        writeBE16(UInt16(pesLen), into: &pack, at: q + 4)
        pack[q + 6] = 0x81 // MPEG-2 PES, non-scrambled
        pack[q + 7] = 0x80 // PTS present
        pack[q + 8] = 0x05 // PTS length
        writePTS(pts90k, into: &pack, at: q + 9)
        pack[q + 14] = 0x20 // Subpicture stream #0
        q += 15
        pack.replaceSubrange(q..<(q + spu.count), with: spu)
        q += spu.count

        // Padding PES fills remaining bytes of the 2048-byte pack
        let rem = Self.sectorSize - q
        if rem >= 6 {
            pack[q] = 0x00; pack[q + 1] = 0x00; pack[q + 2] = 0x01; pack[q + 3] = 0xBE
            writeBE16(UInt16(rem - 6), into: &pack, at: q + 4)
            for idx in (q + 6)..<Self.sectorSize {
                pack[idx] = 0xFF
            }
        }
        return pack
    }

    /// Constructs a spec-valid 4,354-byte VobSub SPU (requiring 3 DVD-Video 2048-byte PES packs)
    /// painting a solid 180x48 vivid-red rectangle at `(180, 340)` on a 720x480 DVD canvas.
    static func makeMultiPackVobSubSPUPayload(stopDelayUnits: UInt16? = 120) -> Data {
        let width = 180
        let height = 48
        let fieldRows = height / 2
        let rowBytes = width / 2 // 0x55 encodes two 1-pixel runs of color index 1
        let fieldBytes = fieldRows * rowBytes // 2,160 bytes per field
        let topFieldOffset = 4
        let botFieldOffset = topFieldOffset + fieldBytes
        let dcsqtOffset = botFieldOffset + fieldBytes

        let x1 = 180, x2 = 180 + width - 1, y1 = 340, y2 = 340 + height - 1
        let dcsq0Size = 2 + 2 + 3 + 3 + 7 + 5 + 1 + 1 // 24 bytes
        let dcsq1Offset = dcsqtOffset + dcsq0Size
        let dcsq1Size = stopDelayUnits != nil ? (2 + 2 + 1 + 1) : 0
        let spuTotalSize = dcsq1Offset + dcsq1Size

        var spu = Data(count: spuTotalSize)
        writeBE16(UInt16(spuTotalSize), into: &spu, at: 0)
        writeBE16(UInt16(dcsqtOffset), into: &spu, at: 2)
        for idx in topFieldOffset..<dcsqtOffset {
            spu[idx] = 0x55
        }

        var p = dcsqtOffset
        writeBE16(0, into: &spu, at: p); p += 2
        writeBE16(UInt16(stopDelayUnits != nil ? dcsq1Offset : dcsqtOffset), into: &spu, at: p); p += 2
        spu[p] = 0x03; spu[p + 1] = 0x21; spu[p + 2] = 0x10; p += 3 // SET_COLOR: e2=2, e1=1, p=1, b=0
        spu[p] = 0x04; spu[p + 1] = 0xFF; spu[p + 2] = 0xF0; p += 3 // SET_CONTR: e2=15, e1=15, p=15, b=0
        spu[p] = 0x05 // SET_DAREA
        spu[p + 1] = UInt8((x1 >> 4) & 0xFF)
        spu[p + 2] = UInt8(((x1 & 0x0F) << 4) | ((x2 >> 8) & 0x0F))
        spu[p + 3] = UInt8(x2 & 0xFF)
        spu[p + 4] = UInt8((y1 >> 4) & 0xFF)
        spu[p + 5] = UInt8(((y1 & 0x0F) << 4) | ((y2 >> 8) & 0x0F))
        spu[p + 6] = UInt8(y2 & 0xFF)
        p += 7
        spu[p] = 0x06 // SET_DSPXA
        writeBE16(UInt16(topFieldOffset), into: &spu, at: p + 1)
        writeBE16(UInt16(botFieldOffset), into: &spu, at: p + 3)
        p += 5
        spu[p] = 0x01; p += 1 // STA_DSP
        spu[p] = 0xFF; p += 1 // CMD_END

        if let stopDelayUnits {
            writeBE16(stopDelayUnits, into: &spu, at: p); p += 2
            writeBE16(UInt16(dcsq1Offset), into: &spu, at: p); p += 2
            spu[p] = 0x02; p += 1 // STP_DSP
            spu[p] = 0xFF // CMD_END
        }
        return spu
    }

    /// Encapsulates an arbitrary-size VobSub SPU across consecutive 2048-byte DVD-Video Private
    /// Stream 1 (`0xBD`, substream `0x20`) packs per DVD-Video 1.1: PTS on pack #1 only, and
    /// `PTS_DTS_flags = 0x00` (no PTS) on continuation packs #2..#N.
    static func makeVobSubPESPackets(from spu: Data, pts90k: UInt64, scr90k: UInt64) -> [Data] {
        var packs: [Data] = []
        var offset = 0
        var packIndex = 0
        while offset < spu.count {
            let isFirst = packIndex == 0
            // Pack header (14) + PES start/len/flags (9) + optional PTS (5) + substream ID (1).
            let headerBytes = 14 + (isFirst ? 15 : 10)
            let maxPayload = Self.sectorSize - headerBytes
            let chunkLen = min(maxPayload, spu.count - offset)
            let chunk = spu[offset..<(offset + chunkLen)]

            var pack = Data(count: Self.sectorSize)
            pack[0] = 0x00; pack[1] = 0x00; pack[2] = 0x01; pack[3] = 0xBA
            writeSCR(scr90k + UInt64(packIndex * 180), into: &pack, at: 4)
            pack[10] = 0x01; pack[11] = 0x89; pack[12] = 0xC3; pack[13] = 0xF8

            var q = 14
            let pesLen = (isFirst ? 3 + 5 + 1 : 3 + 1) + chunkLen
            pack[q] = 0x00; pack[q + 1] = 0x00; pack[q + 2] = 0x01; pack[q + 3] = 0xBD
            writeBE16(UInt16(pesLen), into: &pack, at: q + 4)
            pack[q + 6] = 0x81
            if isFirst {
                pack[q + 7] = 0x80 // PTS present
                pack[q + 8] = 0x05 // PTS length
                writePTS(pts90k, into: &pack, at: q + 9)
                pack[q + 14] = 0x20 // Subpicture stream #0
                q += 15
            } else {
                pack[q + 7] = 0x00 // No PTS on continuation PES packs (DVD-Video 1.1)
                pack[q + 8] = 0x00
                pack[q + 9] = 0x20 // Subpicture stream #0
                q += 10
            }
            pack.replaceSubrange(q..<(q + chunkLen), with: chunk)
            q += chunkLen

            let rem = Self.sectorSize - q
            if rem >= 6 {
                pack[q] = 0x00; pack[q + 1] = 0x00; pack[q + 2] = 0x01; pack[q + 3] = 0xBE
                writeBE16(UInt16(rem - 6), into: &pack, at: q + 4)
                for idx in (q + 6)..<Self.sectorSize {
                    pack[idx] = 0xFF
                }
            }
            packs.append(pack)
            offset += chunkLen
            packIndex += 1
        }
        return packs
    }

    // MARK: - IFO/BUP Writers

    private func writeVTS(_ spec: VTSSpec) throws -> UInt32 {
        let pttSector = buildVTSPTTTable(spec)
        let pgcitSector = buildVTSPGCIT(spec)
        let cadtSector = buildVTSCADT(spec)
        let admapSector = buildVTSVOBUADMAP(spec)

        let pttSectorCount = UInt32(pttSector.count / Self.sectorSize)
        let pgcitSectorCount = UInt32(pgcitSector.count / Self.sectorSize)
        let cadtSectorCount = UInt32(cadtSector.count / Self.sectorSize)
        let admapSectorCount = UInt32(admapSector.count / Self.sectorSize)

        let pttStart: UInt32 = 1
        let pgcitStart = pttStart + pttSectorCount
        let cadtStart = pgcitStart + pgcitSectorCount
        let admapStart = cadtStart + cadtSectorCount
        let ifoSectors = admapStart + admapSectorCount

        let totalVOBSectors = spec.cells.reduce(UInt32(0)) { $0 + UInt32($1.rawData.count / Self.sectorSize) }
        let totalVTSSectors = ifoSectors + totalVOBSectors + ifoSectors

        var mat = Data(count: Self.sectorSize)
        mat.replaceSubrange(0..<12, with: Data("DVDVIDEO-VTS".utf8))
        writeBE32(totalVTSSectors - 1, into: &mat, at: 0x0C) // vts_last_sector
        writeBE32(ifoSectors - 1, into: &mat, at: 0x1C)      // vtsi_last_sector
        mat[0x21] = 0x11                                     // spec version 1.1
        writeBE32(0x07FF, into: &mat, at: 0x80)              // vtsi_last_byte
        writeBE32(ifoSectors, into: &mat, at: 0xC4)          // vtstt_vobs
        writeBE32(pttStart, into: &mat, at: 0xC8)            // vts_ptt_srpt
        writeBE32(pgcitStart, into: &mat, at: 0xCC)          // vts_pgcit
        writeBE32(cadtStart, into: &mat, at: 0xE0)           // vts_c_adt
        writeBE32(admapStart, into: &mat, at: 0xE4)          // vts_vobu_admap

        writeVideoAttr(isPAL: spec.isPAL, isWidescreen: spec.isWidescreen, into: &mat, at: 0x200)
        mat[0x203] = UInt8(spec.audioTracks.count)
        for (idx, audio) in spec.audioTracks.enumerated() {
            writeAudioAttr(audio, into: &mat, at: 0x204 + idx * 8)
        }
        mat[0x255] = UInt8(spec.subpTracks.count)
        for (idx, subp) in spec.subpTracks.enumerated() {
            writeSubpAttr(subp, into: &mat, at: 0x256 + idx * 6)
        }

        var ifo = Data()
        ifo.append(mat)
        ifo.append(pttSector)
        ifo.append(pgcitSector)
        ifo.append(cadtSector)
        ifo.append(admapSector)

        let prefix = String(format: "VTS_%02d", spec.number)
        try ifo.write(to: videoTSURL.appending(path: "\(prefix)_0.IFO"), options: .atomic)
        try ifo.write(to: videoTSURL.appending(path: "\(prefix)_0.BUP"), options: .atomic)

        if spec.splitAfterFirstCell, spec.cells.count >= 2 {
            try spec.cells[0].rawData.write(to: videoTSURL.appending(path: "\(prefix)_1.VOB"), options: .atomic)
            var rest = Data()
            for cell in spec.cells.dropFirst() {
                rest.append(cell.rawData)
            }
            try rest.write(to: videoTSURL.appending(path: "\(prefix)_2.VOB"), options: .atomic)
        } else {
            var all = Data()
            for cell in spec.cells {
                all.append(cell.rawData)
            }
            try all.write(to: videoTSURL.appending(path: "\(prefix)_1.VOB"), options: .atomic)
        }

        return totalVTSSectors
    }

    private func writeVMG(vtsList: [(VTSSpec, UInt32)]) throws {
        var ttSRPT = Data()
        let titleEntries: [(vtsNr: UInt8, vtsTTN: UInt8, pttCount: UInt16, vtsSector: UInt32)] = {
            var entries: [(UInt8, UInt8, UInt16, UInt32)] = []
            var sectorOffset: UInt32 = 6 // 3 IFO + 3 BUP sectors for VIDEO_TS
            for (vts, sectors) in vtsList {
                for (idx, mapping) in vts.titlePGCMapping.enumerated() {
                    entries.append((UInt8(vts.number), UInt8(idx + 1), UInt16(mapping.programCount), sectorOffset))
                }
                sectorOffset += sectors
            }
            return entries
        }()

        let ttByteLen = 8 + titleEntries.count * 12
        ttSRPT = Data(count: Self.padToSector(ttByteLen))
        writeBE16(UInt16(titleEntries.count), into: &ttSRPT, at: 0)
        writeBE32(UInt32(ttByteLen - 1), into: &ttSRPT, at: 4)
        for (idx, entry) in titleEntries.enumerated() {
            let off = 8 + idx * 12
            ttSRPT[off + 0] = 0x3C                                // sequential PGC title
            ttSRPT[off + 1] = 1                                   // nr_of_angles = 1
            writeBE16(entry.pttCount, into: &ttSRPT, at: off + 2) // nr_of_ptts
            writeBE16(0, into: &ttSRPT, at: off + 4)              // parental_id
            ttSRPT[off + 6] = entry.vtsNr                         // title_set_nr
            ttSRPT[off + 7] = entry.vtsTTN                        // vts_ttn
            writeBE32(entry.vtsSector, into: &ttSRPT, at: off + 8)
        }

        // VTS_ATRT (sector 2)
        let attrRecordSize = 542
        let atrtHeader = 8 + vtsList.count * 4
        let atrtTotal = atrtHeader + vtsList.count * attrRecordSize
        var atrt = Data(count: Self.padToSector(atrtTotal))
        writeBE16(UInt16(vtsList.count), into: &atrt, at: 0)
        writeBE32(UInt32(atrtTotal - 1), into: &atrt, at: 4)
        for (idx, (vts, _)) in vtsList.enumerated() {
            let recOffset = atrtHeader + idx * attrRecordSize
            writeBE32(UInt32(recOffset), into: &atrt, at: 8 + idx * 4)
            writeBE32(UInt32(attrRecordSize - 1), into: &atrt, at: recOffset)
            // vtstt_vobs_video_attr starts at offset 264 inside vts_attributes_t
            writeVideoAttr(isPAL: vts.isPAL, isWidescreen: vts.isWidescreen, into: &atrt, at: recOffset + 264)
            atrt[recOffset + 267] = UInt8(vts.audioTracks.count)
            for (aIdx, audio) in vts.audioTracks.enumerated() {
                writeAudioAttr(audio, into: &atrt, at: recOffset + 268 + aIdx * 8)
            }
            atrt[recOffset + 349] = UInt8(vts.subpTracks.count)
            for (sIdx, subp) in vts.subpTracks.enumerated() {
                writeSubpAttr(subp, into: &atrt, at: recOffset + 350 + sIdx * 6)
            }
        }

        let ttSectors = UInt32(ttSRPT.count / Self.sectorSize)
        let atrtSectors = UInt32(atrt.count / Self.sectorSize)
        let vmgIFOSectors = 1 + ttSectors + atrtSectors

        var vmgi = Data(count: Self.sectorSize)
        vmgi.replaceSubrange(0..<12, with: Data("DVDVIDEO-VMG".utf8))
        writeBE32(vmgIFOSectors * 2 - 1, into: &vmgi, at: 0x0C) // vmg_last_sector
        writeBE32(vmgIFOSectors - 1, into: &vmgi, at: 0x1C)     // vmgi_last_sector
        vmgi[0x21] = 0x11                                       // spec version 1.1
        writeBE16(1, into: &vmgi, at: 0x26)                     // nr_of_volumes
        writeBE16(1, into: &vmgi, at: 0x28)                     // this_volume_nr
        vmgi[0x2A] = 1                                          // disc_side
        writeBE16(UInt16(vtsList.count), into: &vmgi, at: 0x3E) // vmg_nr_of_title_sets
        writeBE32(0x07FF, into: &vmgi, at: 0x80)                // vmgi_last_byte
        writeBE32(0x0400, into: &vmgi, at: 0x84)                // first_play_pgc at 0x400 inside sector 0
        writeBE32(1, into: &vmgi, at: 0xC4)                     // tt_srpt sector
        writeBE32(1 + ttSectors, into: &vmgi, at: 0xD0)         // vts_atrt sector

        // Populate first_play_pgc at 0x400 with a single pre-command `JumpTT 1` so libdvdnav's
        // vm_start() transitions cleanly into Title 1 instead of setting vm->stopped = 1.
        let fpBase = 0x0400
        let fpCmdOffset = 236
        writeBE16(UInt16(fpCmdOffset), into: &vmgi, at: fpBase + 228)       // command_tbl_offset
        let fpCmd = fpBase + fpCmdOffset
        writeBE16(1, into: &vmgi, at: fpCmd + 0)                            // nr_of_pre = 1
        writeBE16(0, into: &vmgi, at: fpCmd + 2)                            // nr_of_post = 0
        writeBE16(0, into: &vmgi, at: fpCmd + 4)                            // nr_of_cell = 0
        writeBE16(15, into: &vmgi, at: fpCmd + 6)                           // last_byte (8 + 8 - 1)
        let jumpTT1: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00]
        vmgi.replaceSubrange((fpCmd + 8)..<(fpCmd + 16), with: jumpTT1)

        var vmg = Data()
        vmg.append(vmgi)
        vmg.append(ttSRPT)
        vmg.append(atrt)

        try vmg.write(to: videoTSURL.appending(path: "VIDEO_TS.IFO"), options: .atomic)
        try vmg.write(to: videoTSURL.appending(path: "VIDEO_TS.BUP"), options: .atomic)
    }

    private func buildVTSPTTTable(_ spec: VTSSpec) -> Data {
        let count = spec.titlePGCMapping.count
        let offsetsStart = 8
        var entriesStart = offsetsStart + count * 4
        var totalSize = entriesStart
        var offsets: [UInt32] = []
        for mapping in spec.titlePGCMapping {
            offsets.append(UInt32(totalSize))
            totalSize += mapping.programCount * 4
        }
        var data = Data(count: Self.padToSector(totalSize))
        writeBE16(UInt16(count), into: &data, at: 0)
        writeBE32(UInt32(totalSize - 1), into: &data, at: 4)
        for (idx, off) in offsets.enumerated() {
            writeBE32(off, into: &data, at: offsetsStart + idx * 4)
        }
        for (idx, mapping) in spec.titlePGCMapping.enumerated() {
            entriesStart = Int(offsets[idx])
            for pgn in 1...mapping.programCount {
                writeBE16(mapping.pgcn, into: &data, at: entriesStart + (pgn - 1) * 4)
                writeBE16(UInt16(pgn), into: &data, at: entriesStart + (pgn - 1) * 4 + 2)
            }
        }
        return data
    }

    private func buildVTSPGCIT(_ spec: VTSSpec) -> Data {
        let pgcCount = spec.pgcs.count
        var pgcBlobs: [Data] = []
        for pgc in spec.pgcs {
            pgcBlobs.append(buildPGCBytes(pgc, isPAL: spec.isPAL, isWidescreen: spec.isWidescreen))
        }
        let srpStart = 8
        let pgcsStart = srpStart + pgcCount * 8
        var runningOffset = pgcsStart
        var pgcOffsets: [UInt32] = []
        for blob in pgcBlobs {
            pgcOffsets.append(UInt32(runningOffset))
            runningOffset += blob.count
        }
        var data = Data(count: Self.padToSector(runningOffset))
        writeBE16(UInt16(pgcCount), into: &data, at: 0)
        writeBE32(UInt32(runningOffset - 1), into: &data, at: 4)
        for idx in 0..<pgcCount {
            let srp = srpStart + idx * 8
            data[srp] = UInt8(0x80 | (idx + 1)) // entry PGC for VTS TTN idx+1
            writeBE32(pgcOffsets[idx], into: &data, at: srp + 4)
            let start = Int(pgcOffsets[idx])
            data.replaceSubrange(start..<(start + pgcBlobs[idx].count), with: pgcBlobs[idx])
        }
        return data
    }

    private func buildPGCBytes(_ pgc: PGCSpec, isPAL: Bool, isWidescreen: Bool) -> Data {
        let pgcBaseSize = 236
        if pgc.isStub || pgc.cells.isEmpty {
            var stub = Data(count: pgcBaseSize)
            for idx in 0..<16 {
                Self.writeBE32(pgc.palette[idx], into: &stub, at: 164 + idx * 4)
            }
            return stub
        }

        let progMapOffset = pgcBaseSize
        let progMapPadded = (pgc.programStartCells.count + 1) & ~1
        let cellPlaybackOffset = progMapOffset + progMapPadded
        let cellPlaybackSize = pgc.cells.count * 24
        let cellPositionOffset = cellPlaybackOffset + cellPlaybackSize
        let cellPositionSize = pgc.cells.count * 4
        let totalSize = cellPositionOffset + cellPositionSize

        var buf = Data(count: totalSize)
        buf[2] = UInt8(pgc.programStartCells.count)
        buf[3] = UInt8(pgc.cells.count)
        let totalTicks = pgc.cells.reduce(Int64(0)) { $0 + $1.durationTicks90k }
        Self.writeDVDTime(ticks90k: totalTicks, isPAL: isPAL, into: &buf, at: 4)

        // audio_control[8] at offset 12 (2 bytes each)
        for audioIdx in pgc.activeAudioIndices where audioIdx < 8 {
            let ctrl = UInt16(0x8000 | (audioIdx << 8))
            Self.writeBE16(ctrl, into: &buf, at: 12 + audioIdx * 2)
        }
        // subp_control[32] at offset 28 (4 bytes each)
        for subpIdx in pgc.activeSubpIndices where subpIdx < 32 {
            let ctrl: UInt32 = isWidescreen
                ? (0x8000_0000 | (UInt32(subpIdx) << 16))
                : (0x8000_0000 | (UInt32(subpIdx) << 24))
            Self.writeBE32(ctrl, into: &buf, at: 28 + subpIdx * 4)
        }
        // palette[16] at offset 164 (4 bytes each, big-endian 0x00YYCrCb)
        for idx in 0..<16 {
            Self.writeBE32(pgc.palette[idx], into: &buf, at: 164 + idx * 4)
        }

        Self.writeBE16(0, into: &buf, at: 228)                           // command_tbl_offset
        Self.writeBE16(UInt16(progMapOffset), into: &buf, at: 230)       // program_map_offset
        Self.writeBE16(UInt16(cellPlaybackOffset), into: &buf, at: 232)  // cell_playback_offset
        Self.writeBE16(UInt16(cellPositionOffset), into: &buf, at: 234)  // cell_position_offset

        for (idx, startCell) in pgc.programStartCells.enumerated() {
            buf[progMapOffset + idx] = startCell
        }
        for (idx, cell) in pgc.cells.enumerated() {
            let off = cellPlaybackOffset + idx * 24
            // Cell 1+ discontinuity flag if VOB ID changed
            let stcDiscont: UInt8 = (idx > 0 && cell.vobID != pgc.cells[idx - 1].vobID) ? 0x02 : 0x00
            buf[off + 0] = stcDiscont
            Self.writeDVDTime(ticks90k: cell.durationTicks90k, isPAL: isPAL, into: &buf, at: off + 4)
            Self.writeBE32(cell.firstSector, into: &buf, at: off + 8)
            Self.writeBE32(0, into: &buf, at: off + 12)
            Self.writeBE32(cell.lastVOBUStartSector, into: &buf, at: off + 16)
            Self.writeBE32(cell.lastSector, into: &buf, at: off + 20)

            let posOff = cellPositionOffset + idx * 4
            Self.writeBE16(cell.vobID, into: &buf, at: posOff)
            buf[posOff + 2] = 0
            buf[posOff + 3] = cell.cellID
        }
        return buf
    }

    private func buildVTSCADT(_ spec: VTSSpec) -> Data {
        let totalBytes = 8 + spec.cells.count * 12
        var data = Data(count: Self.padToSector(totalBytes))
        let uniqueVOBs = Set(spec.cells.map(\.vobID)).count
        writeBE16(UInt16(max(1, uniqueVOBs)), into: &data, at: 0)
        writeBE32(UInt32(totalBytes - 1), into: &data, at: 4)
        for (idx, cell) in spec.cells.enumerated() {
            let off = 8 + idx * 12
            writeBE16(cell.vobID, into: &data, at: off)
            data[off + 2] = cell.cellID
            data[off + 3] = 0
            writeBE32(cell.firstSector, into: &data, at: off + 4)
            writeBE32(cell.lastSector, into: &data, at: off + 8)
        }
        return data
    }

    private func buildVTSVOBUADMAP(_ spec: VTSSpec) -> Data {
        let allSectors = spec.cells.flatMap(\.vobuStartSectors)
        let totalBytes = 4 + allSectors.count * 4
        var data = Data(count: Self.padToSector(totalBytes))
        writeBE32(UInt32(totalBytes - 1), into: &data, at: 0)
        for (idx, sector) in allSectors.enumerated() {
            writeBE32(sector, into: &data, at: 4 + idx * 4)
        }
        return data
    }

    // MARK: - Bitfield & Binary Helpers

    private func writeVideoAttr(isPAL: Bool, isWidescreen: Bool, into data: inout Data, at offset: Int) {
        // video_attr_t (big-endian bit layout read by libdvdread bitreader):
        // Byte 0: mpeg_version(2)=1 (MPEG-2) | video_format(2)=(0 NTSC / 1 PAL) | dar(2)=(0 4:3 / 3 16:9) | permitted_df(2)=0
        // Byte 1: line21_cc(2)=0 | unknown(1)=0 | bit_rate(1)=0 | picture_size(2)=0 (720) | letterboxed(1)=0 | film_mode(1)=0
        let mpeg2: UInt8 = 1 << 6
        let format: UInt8 = (isPAL ? 1 : 0) << 4
        let dar: UInt8 = (isWidescreen ? 3 : 0) << 2
        data[offset] = mpeg2 | format | dar
        data[offset + 1] = 0x00
    }

    private func writeAudioAttr(_ spec: VTSAudioSpec, into data: inout Data, at offset: Int) {
        // Byte 0: audio_format(3)=0 (AC-3) | mc_ext(1)=0 | lang_type(2)=1 | app_mode(2)=0 -> 0x04
        // Byte 1: quantization(2)=0 | sample_freq(2)=0 (48kHz) | unknown(1)=0 | channels(3)=(channels-1)
        data[offset] = 0x04
        data[offset + 1] = UInt8(max(0, min(7, spec.channels - 1)))
        let chars = Array(spec.langCode.utf8)
        data[offset + 2] = chars.count >= 2 ? chars[0] : 0
        data[offset + 3] = chars.count >= 2 ? chars[1] : 0
        data[offset + 4] = 0
        data[offset + 5] = 1 // normal
        data[offset + 6] = 0
        data[offset + 7] = 0
    }

    private func writeSubpAttr(_ spec: VTSSubpSpec, into data: inout Data, at offset: Int) {
        // Byte 0: code_mode(3)=0 (RLE) | zero1(3)=0 | type(2)=1 (language) -> 0x01
        data[offset] = 0x01
        data[offset + 1] = 0
        let chars = Array(spec.langCode.utf8)
        data[offset + 2] = chars.count >= 2 ? chars[0] : 0
        data[offset + 3] = chars.count >= 2 ? chars[1] : 0
        data[offset + 4] = spec.isForced ? 9 : 0
        data[offset + 5] = spec.isForced ? 9 : 1
    }

    private static func padToSector(_ size: Int) -> Int {
        let blocks = max(1, (size + Self.sectorSize - 1) / Self.sectorSize)
        return blocks * Self.sectorSize
    }

    private static func toBCD(_ value: Int) -> UInt8 {
        let clamped = max(0, min(99, value))
        return UInt8(((clamped / 10) << 4) | (clamped % 10))
    }

    private static func writeDVDTime(ticks90k: Int64, isPAL: Bool, into data: inout Data, at offset: Int) {
        let totalSecs = max(0, ticks90k / 90_000)
        let remTicks = max(0, ticks90k % 90_000)
        let frameTicks: Int64 = isPAL ? 3_600 : 3_003
        let maxFrame = isPAL ? 24 : 29
        let frames = min(maxFrame, Int(remTicks / frameTicks))
        let hours = Int(totalSecs / 3_600)
        let mins = Int((totalSecs % 3_600) / 60)
        let secs = Int(totalSecs % 60)
        let rateBits: UInt8 = isPAL ? 0x40 : 0xC0
        data[offset + 0] = toBCD(hours)
        data[offset + 1] = toBCD(mins)
        data[offset + 2] = toBCD(secs)
        data[offset + 3] = rateBits | toBCD(frames)
    }

    private static func writeSCR(_ scrBase: UInt64, into data: inout Data, at offset: Int) {
        let b = scrBase & 0x1_FFFF_FFFF
        data[offset + 0] = UInt8(0x44 | ((b >> 27) & 0x38) | ((b >> 28) & 0x03))
        data[offset + 1] = UInt8((b >> 20) & 0xFF)
        data[offset + 2] = UInt8(0x04 | ((b >> 12) & 0xF8) | ((b >> 13) & 0x03))
        data[offset + 3] = UInt8((b >> 5) & 0xFF)
        data[offset + 4] = UInt8(0x04 | ((b & 0x1F) << 3))
        data[offset + 5] = 0x01
    }

    private static func writePTS(_ pts: UInt64, into data: inout Data, at offset: Int) {
        let p = pts & 0x1_FFFF_FFFF
        data[offset + 0] = UInt8(0x21 | ((p >> 29) & 0x0E))
        data[offset + 1] = UInt8((p >> 22) & 0xFF)
        data[offset + 2] = UInt8(0x01 | ((p >> 14) & 0xFE))
        data[offset + 3] = UInt8((p >> 7) & 0xFF)
        data[offset + 4] = UInt8(0x01 | ((p << 1) & 0xFE))
    }

    private func writeBE16(_ value: UInt16, into data: inout Data, at offset: Int) {
        Self.writeBE16(value, into: &data, at: offset)
    }

    private func writeBE32(_ value: UInt32, into data: inout Data, at offset: Int) {
        Self.writeBE32(value, into: &data, at: offset)
    }

    private static func writeBE16(_ value: UInt16, into data: inout Data, at offset: Int) {
        data[offset] = UInt8((value >> 8) & 0xFF)
        data[offset + 1] = UInt8(value & 0xFF)
    }

    private static func writeBE32(_ value: UInt32, into data: inout Data, at offset: Int) {
        data[offset] = UInt8((value >> 24) & 0xFF)
        data[offset + 1] = UInt8((value >> 16) & 0xFF)
        data[offset + 2] = UInt8((value >> 8) & 0xFF)
        data[offset + 3] = UInt8(value & 0xFF)
    }
}
