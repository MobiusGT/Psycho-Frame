import CoreMedia
import CoreVideo
import Foundation

extension VideoOutput {
    /// Per-session display metadata overrides applied lazily via a zero-copy IOSurface alias.
    package struct DisplayOverrides: Sendable, Hashable {
        package struct CleanAperture: Sendable, Hashable {
            package var width: Int
            package var height: Int
            package var horizontalOffset: Double
            package var verticalOffset: Double

            package init(width: Int, height: Int, horizontalOffset: Double, verticalOffset: Double) {
                self.width = width
                self.height = height
                self.horizontalOffset = horizontalOffset
                self.verticalOffset = verticalOffset
            }
        }

        package struct AspectRatio: Sendable, Hashable {
            package var horizontal: Int
            package var vertical: Int

            package init(horizontal: Int, vertical: Int) {
                self.horizontal = horizontal
                self.vertical = vertical
            }
        }

        package var colorPrimaries: String?
        package var transferFunction: String?
        package var yCbCrMatrix: String?
        package var gammaLevel: Double?
        package var removeCleanAperture: Bool
        package var cleanAperture: CleanAperture?
        package var pixelAspectRatio: AspectRatio?

        package init(
            colorPrimaries: String? = nil,
            transferFunction: String? = nil,
            yCbCrMatrix: String? = nil,
            gammaLevel: Double? = nil,
            removeCleanAperture: Bool = false,
            cleanAperture: CleanAperture? = nil,
            pixelAspectRatio: AspectRatio? = nil
        ) {
            self.colorPrimaries = colorPrimaries
            self.transferFunction = transferFunction
            self.yCbCrMatrix = yCbCrMatrix
            self.gammaLevel = gammaLevel
            self.removeCleanAperture = removeCleanAperture
            self.cleanAperture = cleanAperture
            self.pixelAspectRatio = pixelAspectRatio
        }

        package var isIdentity: Bool {
            colorPrimaries == nil
                && transferFunction == nil
                && yCbCrMatrix == nil
                && gammaLevel == nil
                && !removeCleanAperture
                && cleanAperture == nil
                && pixelAspectRatio == nil
        }
    }

    /// Creates a zero-copy `CVPixelBuffer` alias over the same `IOSurface` carrying overridden
    /// color, clean-aperture, and pixel-aspect attachments without mutating the cached source buffer.
    static func applyingOverrides(_ overrides: DisplayOverrides, to source: CVPixelBuffer) -> CVPixelBuffer? {
        guard !overrides.isIdentity,
              let surface = CVPixelBufferGetIOSurface(source)?.takeUnretainedValue() else { return nil }
        var created: Unmanaged<CVPixelBuffer>?
        let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true]
        guard CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, attributes as CFDictionary, &created) == kCVReturnSuccess,
              let alias = created?.takeRetainedValue() else { return nil }
        CVBufferPropagateAttachments(source, alias)
        if let primaries = overrides.colorPrimaries {
            CVBufferSetAttachment(alias, kCVImageBufferColorPrimariesKey, primaries as CFString, .shouldPropagate)
        }
        if let transfer = overrides.transferFunction {
            CVBufferSetAttachment(alias, kCVImageBufferTransferFunctionKey, transfer as CFString, .shouldPropagate)
            if let gamma = overrides.gammaLevel {
                CVBufferSetAttachment(alias, kCVImageBufferGammaLevelKey, gamma as CFNumber, .shouldPropagate)
            } else {
                CVBufferRemoveAttachment(alias, kCVImageBufferGammaLevelKey)
            }
        }
        if let matrix = overrides.yCbCrMatrix {
            CVBufferSetAttachment(alias, kCVImageBufferYCbCrMatrixKey, matrix as CFString, .shouldPropagate)
        }
        if overrides.removeCleanAperture {
            CVBufferRemoveAttachment(alias, kCVImageBufferCleanApertureKey)
            CVBufferRemoveAttachment(alias, kCVImageBufferPreferredCleanApertureKey)
        } else if let aperture = overrides.cleanAperture {
            let dict: [CFString: Any] = [
                kCVImageBufferCleanApertureWidthKey: aperture.width,
                kCVImageBufferCleanApertureHeightKey: aperture.height,
                kCVImageBufferCleanApertureHorizontalOffsetKey: aperture.horizontalOffset,
                kCVImageBufferCleanApertureVerticalOffsetKey: aperture.verticalOffset,
            ]
            CVBufferRemoveAttachment(alias, kCVImageBufferPreferredCleanApertureKey)
            CVBufferSetAttachment(alias, kCVImageBufferCleanApertureKey, dict as CFDictionary, .shouldPropagate)
        }
        if let aspect = overrides.pixelAspectRatio {
            let dict: [CFString: Any] = [
                kCVImageBufferPixelAspectRatioHorizontalSpacingKey: aspect.horizontal,
                kCVImageBufferPixelAspectRatioVerticalSpacingKey: aspect.vertical,
            ]
            CVBufferSetAttachment(alias, kCVImageBufferPixelAspectRatioKey, dict as CFDictionary, .shouldPropagate)
        }
        return alias
    }

    /// Flushes and enqueues an already-decoded cached frame in a single actor turn.
    package func presentImmediately(_ frame: DecodedFrame, generation: UInt64) async -> EnqueueOutcome {
        setGeneration(generation)
        guard !isDetached else { return .dropped }
        await flush(removingDisplayedImage: false)
        return await enqueue(frame, releasingSlot: false)
    }
}
