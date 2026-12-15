import AppKit
import ScreenCaptureKit
import Vision

/// Explicit, single-window text lookup. Pixels and OCR results stay in this task.
enum WindowTextFinder {
    static func find(_ request: ShowMeRequest, pid: pid_t, bounds: CGRect) async throws -> [ShowMeControl] {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else { throw ShowMeError.captureDenied }
        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let candidates = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.integral == bounds.integral
        }
        guard candidates.count == 1, let window = candidates.first,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw ShowMeError.changed }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        let scale = min(CGFloat(filter.pointPixelScale), 4096 / max(bounds.width, bounds.height))
        configuration.width = max(1, Int(bounds.width * scale))
        configuration.height = max(1, Int(bounds.height * scale))
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        try Task.checkCancellation()
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        try Task.checkCancellation()
        return try await matches(request, image: image, bounds: bounds)
    }

    static func matches(_ request: ShowMeRequest, image: CGImage, bounds: CGRect) async throws -> [ShowMeControl] {
        try await AsyncTimeout.run(seconds: 5, timeoutError: ShowMeError.limit) {
            try recognize(request, image: image, bounds: bounds)
        }
    }

    private static func recognize(_ request: ShowMeRequest, image: CGImage, bounds: CGRect) throws -> [ShowMeControl] {
        let recognition = VNRecognizeTextRequest()
        recognition.recognitionLevel = .fast
        recognition.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([recognition])
        try Task.checkCancellation()
        var results: [ShowMeControl] = []
        for observation in recognition.results ?? [] {
            guard let line = observation.topCandidates(1).first, line.confidence >= 0.5, !request.query.isEmpty else { continue }
            let text = line.string
            var start = text.startIndex
            while start < text.endIndex, let range = text.range(of: request.query, options: [.caseInsensitive, .diacriticInsensitive],
                                                                range: start..<text.endIndex), !range.isEmpty {
                start = range.upperBound
                guard let box = try? line.boundingBox(for: range)?.boundingBox else { continue }
                let frame = CGRect(x: bounds.minX + box.minX * bounds.width, y: bounds.minY + (1 - box.maxY) * bounds.height,
                                   width: box.width * bounds.width, height: box.height * bounds.height)
                // Expose only the requested label, never surrounding text from the window.
                results.append(ShowMeControl(id: results.count + 1, label: request.query, role: "VisualText", frame: frame))
                if results.count > 6 { return results }
            }
        }
        return results.filter { $0.frame.isUsableControlFrame }.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
    }
}
