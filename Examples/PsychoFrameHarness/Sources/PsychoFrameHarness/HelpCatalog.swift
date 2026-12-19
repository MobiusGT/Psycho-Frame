import SwiftUI

/// Every hover explanation in the harness. Short titles, one or two plain sentences each.
extension HoverTip {
    // MARK: Top bar

    static let openMedia = HoverTip("Open Media", shortcut: "⌘O",
        "Opens one or more video files for inspection. You can also drop files on the stage.")
    static let openDisc = HoverTip("Open Disc", shortcut: "⇧⌘O",
        "Opens a DVD (VIDEO_TS folder, disc image or IFO, BUP and VOB files) or a decrypted Blu-ray (disc folder, BDMV folder or .mpls), then lists it in the Disc tab.")
    static let subtitlesQuick = HoverTip("Subtitles", shortcut: PlayerShortcut.subtitles.display,
        "Shows or hides the embedded subtitle track and the live ASS overlay together.")
    static let loadSubtitle = HoverTip("Load Subtitle File",
        "Loads an .ass, .ssa, .srt or .vtt file into the active live ASS slot. The video keeps playing.")
    static let mediaTitle = HoverTip("Active Media",
        "The file, DVD title or Blu-ray playlist loaded in this window. Open or drop new media to replace it.")
    static let purpose = HoverTip("Testing & Inspection Harness Only",
        "This window exercises the PsychoFrame library for frame inspection. It is not a general-purpose media player.")
    static let zoomReset = HoverTip("Reset Zoom", shortcut: "⌘0",
        "Returns the picture to 100% and centers the pan.")
    static let overlays = HoverTip("Safe Area and Subtitle Bounds", shortcut: PlayerShortcut.overlays.display,
        "Draws the 93% action-safe (white) and 90% title-safe (cyan) bounds and outlines each subtitle. Overlapping subtitles turn red.")
    static let inspector = HoverTip("Inspector", shortcut: "⌘I",
        "Shows or hides the panel with picture, track, disc and telemetry controls.")

    // MARK: Transport

    static let playPause = HoverTip("Play or Pause", shortcut: PlayerShortcut.playPause.display,
        "Starts or stops playback on the synchronizer clock.")
    static let stepBackward = HoverTip("Step Back 1 Frame", shortcut: PlayerShortcut.stepBackward.display,
        "Pauses and moves back exactly one frame.")
    static let stepForward = HoverTip("Step Forward 1 Frame", shortcut: PlayerShortcut.stepForward.display,
        "Pauses and moves forward exactly one frame.")
    static let previousKeyframe = HoverTip("Previous Keyframe", shortcut: PlayerShortcut.previousKeyframe.display,
        "Seeks to the keyframe before the current position.")
    static let nextKeyframe = HoverTip("Next Keyframe", shortcut: PlayerShortcut.nextKeyframe.display,
        "Seeks to the next keyframe after the current position.")
    static let scrubber = HoverTip("Timeline",
        "Click or drag to seek. Ticks mark chapters, and the waveform shows when Timeline Waveform is on in the Tracks tab.")
    static let timecode = HoverTip("Playback Time",
        "Current position and total duration in hours, minutes, seconds and milliseconds.")
    static let frameIndexExact = HoverTip("Frame Index",
        "Index of the frame on screen, read from the demuxed packet index.")
    static let frameIndexEstimated = HoverTip("Frame Index (Estimated)",
        "Estimated from the nominal frame rate because no packet index is loaded. Variable frame rate media can drift.")
    static let frameRate = HoverTip("Nominal Frame Rate",
        "Frame rate declared by the video stream.")
    static let speed = HoverTip("Playback Speed", shortcut: "[ ] \\",
        "Sets the rate from 0.25× to 2×. Audio keeps its pitch at every rate.")
    static let mute = HoverTip("Mute", shortcut: PlayerShortcut.mute.display,
        "Mutes or unmutes audio. Up and Down Arrow change the volume in 5% steps.")
    static let volume = HoverTip("Volume", shortcut: "↑ ↓",
        "Sets the playback volume. Output stays silent unless REEL_ALLOW_AUDIO is set.")

    // MARK: Inspector tabs

    static func tab(_ tab: InspectorTab) -> HoverTip {
        switch tab {
        case .picture: HoverTip("Picture", "Decoder, deinterlacing, crop, aspect, scaling, zoom and color overrides.")
        case .tracks: HoverTip("Tracks", "Audio and subtitle tracks, the live ASS A/B editor, fonts and overlays.")
        case .disc: HoverTip("Disc", "DVD titles or Blu-ray playlists, with angles, chapters and lossless MKV export.")
        case .telemetry: HoverTip("Telemetry", "Live pipeline, color and frame metrics, A-B range, off-clock capture and the self-test.")
        }
    }

    // MARK: Picture

    static let decoderAutomatic = HoverTip("Automatic Decode",
        "Uses VideoToolbox hardware decoding when available and falls back to software decoding automatically.")
    static let decoderRaw = HoverTip("Raw Software Decode",
        "Decodes on the CPU with libavcodec and forces deinterlacing off, keeping raw interlaced fields and native YCbCr planes for frame and telecine inspection.")
    static let deinterlaceOff = HoverTip("Deinterlace Off", shortcut: PlayerShortcut.deinterlace.display,
        "Shows raw woven frames without deinterlacing, so interlaced motion shows 1-pixel combing.")
    static let deinterlaceAutomatic = HoverTip("Automatic Deinterlace", shortcut: PlayerShortcut.deinterlace.display,
        "Runs the GPU deinterlacer on frames flagged as interlaced. Unavailable while Raw Software decode is active.")
    static let hdrOn = HoverTip("HDR On",
        "Shows HDR10 and HLG video with native EDR headroom on HDR displays. Subtitles stay at SDR reference white. SDR video is unaffected.")
    static let hdrOff = HoverTip("HDR Off",
        "Tone-maps HDR10 and HLG video into SDR, keeping highlight detail instead of clipping it. Subtitles stay at SDR white. SDR video is unaffected.")
    static let cropContainer = HoverTip("Container Crop", shortcut: PlayerShortcut.cycleCrop.display,
        "Applies Matroska PixelCrop insets while keeping the display aspect ratio, matching mpv and IINA.")
    static let cropRaw = HoverTip("Raw Coded", shortcut: PlayerShortcut.cycleCrop.display,
        "Shows the full uncropped coded frame, including overscan and encoder padding.")
    static let aspectDisplay = HoverTip("Display DAR",
        "Scales the frame to its intended display aspect ratio, which corrects non-square anamorphic pixels such as DVD video.")
    static let aspectStorage = HoverTip("Storage PAR",
        "Shows coded pixels 1:1 as square storage pixels without aspect stretching.")
    static let scalingLinear = HoverTip("Linear Scaling",
        "Smooth bilinear filtering for normal viewing.")
    static let scalingNearest = HoverTip("Nearest Scaling",
        "Nearest-neighbor scaling without blur, for inspecting single scanlines and pixels at 200% to 400% zoom.")
    static let zoom = HoverTip("Zoom", shortcut: "⌘+ ⌘-",
        "Magnifies the picture from 100% to 400% in 25% steps, or smoothly with a trackpad pinch on the picture. Decoding is unchanged.")
    static let panX = HoverTip("Pan X", "Moves the zoomed picture left or right. Available above 100% zoom.")
    static let panY = HoverTip("Pan Y", "Moves the zoomed picture up or down. Available above 100% zoom.")
    static let colorReset = HoverTip("Reset Color",
        "Clears every override and returns to the colorimetry tagged in the stream.")

    static let primariesAuto = HoverTip("Auto Primaries", "Uses the color primaries tagged in the stream.")
    static let primaries601 = HoverTip("BT.601 Primaries",
        "Previews SMPTE 170M primaries, used by NTSC DVD and other SD video. Nothing is re-encoded.")
    static let primaries709 = HoverTip("BT.709 Primaries",
        "Previews HD primaries, for streams with missing or wrong tags. Nothing is re-encoded.")
    static let primaries2020 = HoverTip("BT.2020 Primaries",
        "Previews the wide gamut primaries used by UHD and HDR video. Nothing is re-encoded.")
    static let matrixAuto = HoverTip("Auto Matrix",
        "Uses the YCbCr matrix tagged in the stream. Untagged SD video uses BT.601 and HD uses BT.709.")
    static let matrix601 = HoverTip("BT.601 Matrix",
        "Converts YCbCr with the SD matrix, to check DVD or SD sources mistagged as BT.709. Nothing is re-encoded.")
    static let matrix709 = HoverTip("BT.709 Matrix",
        "Converts YCbCr with the HD matrix. Reds and greens that shift against Auto point to a matrix mismatch.")
    static let matrix2020 = HoverTip("BT.2020 Matrix",
        "Converts YCbCr with the non-constant luminance UHD matrix used by HDR10 and HLG.")
    static let transferAuto = HoverTip("Auto Transfer", "Uses the transfer function tagged in the stream.")
    static let transfer709 = HoverTip("BT.709 Transfer",
        "Treats the video as SDR with the standard SD and HD gamma. Nothing is re-encoded.")
    static let transferPQ = HoverTip("PQ Transfer",
        "Treats the video as HDR10 (SMPTE ST 2084). SDR video looks washed out under this override.")
    static let transferHLG = HoverTip("HLG Transfer",
        "Treats the video as Hybrid Log-Gamma HDR (ARIB STD-B67).")
    static let rangeAuto = HoverTip("Auto Range", "Uses the range flag in the stream.")
    static let rangeLimited = HoverTip("Limited Range",
        "Maps levels 16 to 235 to black and white, the norm for broadcast, DVD and Blu-ray video.")
    static let rangeFull = HoverTip("Full Range",
        "Maps levels 0 to 255 to black and white. Crushed or lifted blacks against Auto point to a wrong range flag.")

    // MARK: Tracks

    static let audioTrack = HoverTip("Audio Track",
        "Chooses the audio stream that plays. External appears while a separate audio file is attached.")
    static let attachAudio = HoverTip("Attach External Audio",
        "Plays a separate audio file on the video clock, for checking dubs and sync offsets.")
    static func detachAudio(_ name: String) -> HoverTip {
        HoverTip("Detach External Audio", "Removes \(name) and returns to the embedded audio tracks.")
    }
    static let stepAudio = HoverTip("60 ms Step Audio",
        "Plays a 60 ms audio burst on each frame step, so you can hear where a sound starts. Changing it reloads the media.")
    static let burstPeak = HoverTip("Last Burst Peak",
        "Peak level of the most recent step burst, as a share of full scale.")
    static let waveform = HoverTip("Timeline Waveform",
        "Draws exact-PTS peaks of the active audio track on the timeline. It decodes the whole track in the background, so it is off by default.")
    static let subtitleTrack = HoverTip("Embedded Subtitle Track",
        "Chooses the subtitle stream decoded from the container: text, PGS, VobSub or DVB.")
    static let showEmbedded = HoverTip("Show Embedded",
        "Shows or hides the embedded subtitle track. The live ASS overlay has its own switch.")
    static let showLiveASS = HoverTip("Show Live ASS",
        "Shows or hides the script installed in the active slot, drawn by this player's own libass instance.")
    static let slotPrimary = HoverTip("Slot A (Primary)",
        "Edits and shows the primary live ASS script. Switch slots to compare two versions of a subtitle on the same frame.")
    static let slotSecondary = HoverTip("Slot B (Secondary)",
        "Edits and shows the secondary live ASS script, for A/B comparison against slot A.")
    static let installedScript = HoverTip("Installed Script",
        "What the active slot shows now: a loaded file, an edited script or nothing.")
    static let applyScript = HoverTip("Apply Script",
        "Installs the editor text into the active slot. The overlay updates on the current frame without a reload.")
    static let removeScript = HoverTip("Remove Script", "Clears the script installed in the active slot.")
    static let loadFonts = HoverTip("Load Fonts",
        "Registers font files with this player's libass library, beside the fonts attached to MKV files.")
    static let clearFonts = HoverTip("Clear Fonts",
        "Unregisters the fonts loaded here. Fonts attached to the media stay available.")
    static let safeAreas = HoverTip("Safe Areas",
        "Shows the 93% action-safe (white) and 90% title-safe (cyan) bounds.")
    static let subtitleBounds = HoverTip("Subtitle Bounds",
        "Outlines each rendered subtitle in yellow. Subtitles that overlap turn red.")

    // MARK: Disc

    static let dvdCSS = HoverTip("libdvdcss",
        "Whether a user-installed libdvdcss was found. PsychoFrame never bundles it, and encrypted discs need it.")
    static let dvdTitle = HoverTip("Title",
        "Chooses the DVD title to play. Stub titles are listed but cannot be selected.")
    static let dvdAngle = HoverTip("Angle",
        "Switches camera angles on multi-angle titles. Disabled when the title has one angle.")
    static let exportWhole = HoverTip("Whole Title", "Exports every chapter of the current title.")
    static let exportWholePlaylist = HoverTip("Whole Playlist", "Exports every PlayItem of the current playlist, start to end.")
    static let exportChapters = HoverTip("Chapter Range", "Exports only the chapters from the first to the last chapter set below.")
    static let exportBounds = HoverTip("Chapter Bounds", "First and last chapter included in the export.")
    static let exportMKV = HoverTip("Export MKV",
        "Writes the title to a Matroska file by stream copy: MPEG-2 with RFF flags, every audio stream, VobSub with its palette and chapters. Nothing is re-encoded.")
    static let cancelExport = HoverTip("Cancel Export", "Stops the running export and removes the partial file.")
    static let bdmvPlaylist = HoverTip("Playlist",
        "Chooses the .mpls playlist to play. Stubs under 5 seconds and duplicates are left out, and the longest is chosen first.")
    static let bdmvAngle = HoverTip("Angle",
        "Switches the clip used for multi-angle PlayItems. Disabled when the playlist has one angle.")
    static let bdmvTracks = HoverTip("STN Streams",
        "Streams the playlist declares in its STN table, with the languages shown in the Tracks tab.")
    static let exportBDMV = HoverTip("Export MKV",
        "Writes the playlist to a Matroska file by stream copy: the video, every audio stream (LPCM as PCM), PGS subtitles, languages and chapters. Nothing is re-encoded.")

    static func segment(_ index: Int, clip: String, range: String) -> HoverTip {
        HoverTip("PlayItem \(index)", "Seeks to where clip \(clip).m2ts starts on the timeline. It plays \(range) of that clip.")
    }

    static func chapter(_ index: Int, at time: String) -> HoverTip {
        HoverTip("Chapter \(index)", "Seeks to the start of chapter \(index) at \(time).")
    }

    // MARK: Telemetry

    static let decoderName = HoverTip("Decoder", "Name of the active video decoder.")
    static let decodePath = HoverTip("Decode Path",
        "Hardware means VideoToolbox. Software means libavcodec on the CPU.")
    static let codedSize = HoverTip("Coded Size", "Width and height of the decoded frame before crop and aspect correction.")
    static let pixelFormat = HoverTip("Pixel Format",
        "Four-character code of the frame's pixel buffer, for example 420v for 8-bit 4:2:0 YCbCr.")
    static let dynamicRange = HoverTip("Dynamic Range", "SDR, HDR10, HLG or Dolby Vision, as detected from the stream.")
    static let framePrimaries = HoverTip("Color Primaries", "Primaries of the current frame after any color override.")
    static let frameTransfer = HoverTip("Transfer Function", "Transfer function of the current frame after any color override.")
    static let frameMatrix = HoverTip("YCbCr Matrix", "Matrix used to convert the current frame to RGB, after any color override.")
    static let rangeDepth = HoverTip("Range and Depth", "Limited or full range, and the bits per sample.")
    static let pts = HoverTip("PTS", "Presentation timestamp of the frame on screen, in milliseconds.")
    static let pictureType = HoverTip("Picture Type",
        "I, P or B frame type of the current frame. Key marks a keyframe that seeks can land on directly.")
    static let fieldOrder = HoverTip("Field Order",
        "Progressive, top field first or bottom field first, and whether the frame is flagged as interlaced.")
    static let repeatPict = HoverTip("Repeat Pict",
        "Extra fields the decoder holds this frame for. A 1 marks a repeated field from 3:2 pulldown (RFF).")
    static let effectiveRate = HoverTip("Effective Rate", "Frames presented per second, as measured by the pipeline.")
    static let decodeTime = HoverTip("Decode Time", "Time the decoder took for the most recent frame.")
    static let droppedFrames = HoverTip("Dropped Frames",
        "Frames skipped because they were ready too late. A count that keeps rising means the pipeline cannot keep up.")
    static let avOffset = HoverTip("A/V Offset",
        "Difference between the audio clock and video presentation. Values near zero mean audio and video are in sync.")
    static let ringFrames = HoverTip("GOP Ring Buffer Frames",
        "Decoded frames cached for instant stepping, against the buffer's frame limit.")
    static let ringMemory = HoverTip("GOP Ring Buffer Memory",
        "Memory held by cached frames, against the buffer's cap. The buffer empties under memory pressure.")
    static let libraryVersion = HoverTip("PsychoFrame Version", "Version of the linked PsychoFrame library.")
    static let ffmpegFlavor = HoverTip("FFmpeg Flavor",
        "GPL builds include libdvdread and libdvdnav for DVD support. LGPL builds leave them out. Blu-ray folders work in both.")
    static let abRange = HoverTip("A, B and Pre-roll",
        "Start and end of the range and the lead-in played before A, in milliseconds.")
    static let abLoop = HoverTip("Loop", "Repeats the A-B range until you pause or seek.")
    static let playAB = HoverTip("Play A-B",
        "Seeks to A minus the pre-roll and plays to B. With Loop on, it repeats.")
    static let capturePosition = HoverTip("Capture Position", "Time of the frame to capture, in milliseconds.")
    static let captureSubtitles = HoverTip("Include Subtitles", "Draws the visible subtitles into the captured image.")
    static let capture = HoverTip("Off-Clock Capture",
        "Decodes the frame at that time on a separate path and shows it, without moving the playback clock.")
    static let selfTest = HoverTip("Run Automated Self-Test",
        "Generates synthetic media and checks decoding, seeking, stepping, subtitles, DVD and Blu-ray support. Progress shows below.")
}

extension HoverTip {
    static let workbench = HoverTip("Workbench", "Switch between the inspector, timeline, A/B comparison, live scopes and off-clock tools.")
    static let hybrid = HoverTip("Hybrid decode", "Play in hardware and refine paused frames in software when supported.")
    static let grain = HoverTip("AV1 film grain", "Apply synthesized grain during native software frame extraction.")
    static let chroma = HoverTip("Chroma siting", "Change the position of chroma samples relative to luma.")
    static let fields = HoverTip("Field order", "Override the coded or displayed field order for inspection.")
    static let jump = HoverTip("Go to frame", shortcut: PlayerShortcut.jump.display, "Jump by zero-based ordinal or SMPTE label.")
    static let packets = HoverTip("Packet sizes", "Select a bar to seek. Each bar represents one picture in presentation order.")
    static let scopes = HoverTip("Live scopes", "Measure the cropped source. Move over the picture to probe it and click to lock the point.")
    static let compare = HoverTip("Comparison source", "Attach a silent follower to the leader clock. Use the transport to step both.")
    static let align = HoverTip("Auto-align", "Estimate the offset and drift from audio and picture probes.")
    static let tools = HoverTip("Off-clock tools", "Scan or export on an independent cursor. Cancel stops the active job.")
}
