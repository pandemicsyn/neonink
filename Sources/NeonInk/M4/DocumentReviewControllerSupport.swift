import Darwin
import Foundation
import NeonInkCore

// MARK: - Canonical Keys & Short Formatting

enum DocumentReviewFormatting {
    static func documentKey(for documentID: DocumentID) -> String {
        "\(documentID.libraryID.uuidString.lowercased())::\(documentID.relativePath)"
    }

    static func shortRevision(_ revision: String) -> String {
        let trimmed = revision.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 7 ? String(trimmed.prefix(7)) : trimmed
    }

    static func anchorSurface(for passageSurface: PassageSurfaceKind) -> AnchorSurfaceKind? {
        switch passageSurface {
        case .renderedMarkdown:
            return .renderedMarkdown
        case .markdownSource:
            return .markdownSource
        case .isolatedHTML:
            return .htmlVisibleText
        case .htmlSource:
            return nil
        }
    }

    static func expectedPassageSurface(
        presentationMode: ReaderPresentationMode,
        format: DocumentFormat
    ) -> PassageSurfaceKind? {
        switch presentationMode {
        case .empty:
            return nil
        case .richMarkdown:
            return .renderedMarkdown
        case .isolatedHTML:
            return .isolatedHTML
        case .source:
            switch format {
            case .markdown:
                return .markdownSource
            case .html:
                return .htmlSource
            }
        }
    }

    static func surfaceDisplayName(_ surface: AnchorSurfaceKind) -> String {
        switch surface {
        case .renderedMarkdown:
            return "Rendered view"
        case .markdownSource:
            return "Markdown source view"
        case .htmlVisibleText:
            return "HTML preview"
        }
    }

    static func baselineLabel(for trigger: RevisionBaselineTrigger) -> String {
        switch trigger {
        case .reviewStarted:
            return "Review baseline"
        case .commentCreated:
            return "Commented revision"
        case .explicitAdvance:
            return "Pinned baseline"
        }
    }

    static func presenceMessage(_ presence: ReviewDocumentPresence) -> String {
        switch presence {
        case .present:
            return "Document is available."
        case .deleted:
            return "This document was removed on disk."
        case .excluded:
            return "This document is excluded by library settings."
        case .disconnected:
            return "This document’s library is currently offline."
        }
    }

    static func unavailableComparisonMessage(
        for reason: RevisionBaselineSnapshotUnavailableReason
    ) -> String {
        switch reason {
        case .noBaselineSet:
            return "No review baseline is pinned yet. Set the current revision as baseline to start tracking changes."
        case .notCaptured:
            return "Baseline source text was not captured for this revision."
        case .exceedsPerDocumentLimit(let actualBytes, let limitBytes):
            let actualKB = max(1, actualBytes / 1024)
            let limitKB = max(1, limitBytes / 1024)
            return "Baseline source exceeded the \(limitKB) KiB per-document comparison limit (\(actualKB) KiB)."
        case .exceedsTotalBudget:
            return "Baseline source could not be retained within the comparison storage budget."
        case .evictedForBudget:
            return "Baseline source snapshot was evicted to stay within the storage budget."
        case .expired:
            return "Baseline source snapshot expired."
        case .clearedByUser:
            return "Baseline source snapshot was cleared."
        case .missingFromStorage:
            return "Baseline source snapshot is missing from local storage."
        case .corruptedSnapshot:
            return "Baseline source snapshot failed integrity verification."
        case .documentUnavailable(let presence):
            return presenceMessage(presence)
        case .staleAuthority(_, let lastObserved):
            return "A newer revision (rev \(shortRevision(lastObserved.revision))) has already been observed."
        }
    }

    static func rejectionMessage(_ rejection: RevisionReviewRejection) -> String {
        switch rejection {
        case .invalidRevision:
            return "The current document revision identifier is invalid."
        case .documentMismatch:
            return "The active document changed before the review action completed."
        case .documentUnavailable(_, let presence):
            return presenceMessage(presence)
        case .staleRevision(_, _, let current):
            return "The document changed on disk (now \(shortRevision(current.revision))). Review the latest revision before continuing."
        case .staleAuthority(_, _, let lastObserved):
            return "A newer revision (\(shortRevision(lastObserved.revision)), gen \(lastObserved.revisionGeneration)) has already been observed."
        }
    }

    static func inboxRejectionMessage(_ rejection: ReviewActionRejection) -> String {
        switch rejection {
        case .unknownDocument:
            return "This document is not yet tracked in the review store."
        case .staleRevision(_, _, let currentRevision):
            return "The document changed on disk (now \(shortRevision(currentRevision))). Wait for reload and try again."
        case .documentUnavailable(_, let presence):
            return presenceMessage(presence)
        }
    }

    @MainActor
    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    @MainActor
    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    @MainActor
    static func formatTimestamp(_ date: Date, relativeTo now: Date = Date()) -> String {
        let interval = abs(now.timeIntervalSince(date))
        if interval < 45 {
            return "just now"
        }
        if interval < 24 * 60 * 60 {
            return relativeDateFormatter.localizedString(for: date, relativeTo: now)
        }
        return shortDateFormatter.string(from: date)
    }
}

// MARK: - Live Disk Verification (Off MainActor)

enum LiveDiskVerificationResult: Equatable, Sendable {
    case matches(revision: String)
    case staleOnDisk(liveRevision: String)
    case unavailable(reason: String)
}

enum DocumentReviewDiskVerifier {
    /// Verifies off `@MainActor` that `documentID` inside `library` still resolves to an unexcluded,
    /// non-package, non-symlink regular Markdown or HTML file whose canonical on-disk path and live
    /// bytes match `documentID` and `expectedRevision`.
    static func verifyOffMain(
        documentID: DocumentID,
        in library: LibraryRecord,
        expectedRevision: String
    ) async -> LiveDiskVerificationResult {
        if Task.isCancelled {
            return .unavailable(reason: failureMessage(for: .cancelled, libraryDisplayName: library.displayName))
        }
        let worker = Task.detached(priority: .userInitiated) {
            verifySync(
                documentID: documentID,
                in: library,
                expectedRevision: expectedRevision
            )
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    static func verifySync(
        documentID: DocumentID,
        in library: LibraryRecord,
        expectedRevision: String
    ) -> LiveDiskVerificationResult {
        switch ReviewDocumentVerifier.verify(
            documentID: documentID,
            in: library,
            expectedRevision: expectedRevision
        ) {
        case .matches(let revision, _):
            return .matches(revision: revision)
        case .staleOnDisk(let liveRevision, _):
            return .staleOnDisk(liveRevision: liveRevision)
        case .unavailable(let failure):
            return .unavailable(reason: failureMessage(for: failure, libraryDisplayName: library.displayName))
        }
    }

    private static func failureMessage(
        for failure: ReviewDocumentVerificationFailure,
        libraryDisplayName: String
    ) -> String {
        switch failure {
        case .cancelled:
            return "Verification was cancelled."
        case .libraryMismatch:
            return "This document does not belong to the active library."
        case .libraryUnavailable:
            return "Library “\(libraryDisplayName)” is currently unavailable on disk."
        case .invalidPath:
            return "The document path is invalid."
        case .excludedPath:
            return "This document is hidden or excluded by library settings."
        case .unsupportedFileType:
            return "This file type cannot be verified as a Markdown or HTML document."
        case .symlinkNotAllowed:
            return "Symbolic links cannot be verified as library documents."
        case .notRegularFile:
            return "This path is no longer a regular file on disk."
        case .documentNotFound:
            return "This file is no longer present on disk."
        case .canonicalPathMismatch:
            return "This document’s path no longer matches its on-disk name."
        case .unreadableDocument:
            return "Could not verify the current file bytes on disk."
        }
    }
}

// MARK: - Anchor Capture & Off-Main Resolution

struct HeadingAnchorSpan: Sendable {
    let location: Int
    let title: String
}

struct AnnotationResolutionInput: Sendable {
    let target: ReviewAnnotationTarget
    let anchor: TextQuoteAnchor
}

struct ResolvedAnnotationAnchor: Equatable, Sendable {
    let resolution: AnchorResolution
    let status: ReviewAnchorStatus
    let navigableRange: NSRange?
}

enum AnchorCaptureOutcome: Sendable {
    case captured(TextQuoteAnchor)
    case rejected(String)
}

enum DocumentReviewAnchorEngine {
    static let sizeLimitMessage = "This document is too large for passage anchoring."

    private static func exceedsLimit(_ text: String) -> Bool {
        text.utf16.count > TextQuoteAnchor.maxDocumentUTF16Length
    }

    /// Captures an immutable `TextQuoteAnchor` for `selectionRange` in `visibleText`, expanding
    /// prefix/suffix context up to `TextQuoteAnchor.maxContextUTF16Length` when needed so the
    /// captured anchor resolves unambiguously even across future revisions.
    static func captureUnambiguousAnchor(
        in visibleText: String,
        range selectionRange: NSRange,
        surface: AnchorSurfaceKind,
        revision: String
    ) -> AnchorCaptureOutcome {
        guard !exceedsLimit(visibleText) else { return .rejected(sizeLimitMessage) }
        guard let base = TextQuoteAnchor.capture(
            in: visibleText,
            range: selectionRange,
            surface: surface,
            revision: revision
        ) else {
            return .rejected("Could not anchor the selected passage. Select visible text and try again.")
        }

        var resolver = TextQuoteAnchorBatchResolver(text: visibleText, revision: revision)

        // Verify the base anchor attaches unambiguously on this exact revision.
        guard case .attached(let exactRange) = resolver.resolve(base),
              exactRange == selectionRange else {
            return .rejected("Selected passage could not be uniquely anchored in the current revision.")
        }

        // Probe cross-revision contextual uniqueness (explicitly bypassing the same-revision range fast path).
        if case .attached(let probedRange) = resolver.resolve(base, ignoringRangeHint: true),
           probedRange == selectionRange {
            return .captured(base)
        }

        // Context of 64 UTF-16 units was not unique; widen context cleanly up to 512 UTF-16 units.
        var bestAnchor = base
        for contextLength in [128, 256, TextQuoteAnchor.maxContextUTF16Length] {
            guard let expanded = TextQuoteAnchor.capture(
                      in: visibleText,
                      range: selectionRange,
                      surface: surface,
                      revision: revision,
                      contextLength: contextLength
                  ),
                  !expanded.quote.contains("\0"),
                  !expanded.prefix.contains("\0"),
                  !expanded.suffix.contains("\0") else {
                continue
            }

            if case .attached(let verified) = resolver.resolve(expanded),
               verified == selectionRange {
                bestAnchor = expanded
                if case .attached(let probed) = resolver.resolve(expanded, ignoringRangeHint: true),
                   probed == selectionRange {
                    return .captured(expanded)
                }
            }
        }

        // Even with maximum context (512 UTF-16 units on each side), exact-revision attachment succeeded.
        return .captured(bestAnchor)
    }

    static func verifiesOriginalQuote(_ anchor: TextQuoteAnchor, in text: String, revision: String) -> Bool {
        guard anchor.anchoredRevision == revision,
              case .attached(let range) = anchor.resolve(in: text, revision: revision, ignoringRangeHint: true),
              range == anchor.utf16Range,
              let fresh = TextQuoteAnchor.capture(in: text, range: range, surface: anchor.surface, revision: revision)
        else { return false }
        return fresh.quote.utf16.elementsEqual(anchor.quote.utf16)
            && anchor.prefix.hasSuffix(fresh.prefix) && anchor.suffix.hasPrefix(fresh.suffix)
    }

    /// Resolves all annotations for a single document off `@MainActor`.
    static func resolveBatchOffMain(
        inputs: [AnnotationResolutionInput],
        activeSurface: AnchorSurfaceKind,
        visibleText: String,
        fallbackSurface: AnchorSurfaceKind?,
        fallbackVisibleText: String?,
        revision: String,
        headings: [HeadingAnchorSpan]
    ) async -> [ReviewAnnotationTarget: ResolvedAnnotationAnchor] {
        guard !inputs.isEmpty, !Task.isCancelled else { return [:] }
        let worker = Task.detached(priority: .userInitiated) {
            if Task.isCancelled {
                return [ReviewAnnotationTarget: ResolvedAnnotationAnchor]()
            }

            if exceedsLimit(visibleText) {
                return Dictionary(inputs.map {
                    ($0.target, ResolvedAnnotationAnchor(resolution: .missing, status: .unavailable(detail: sizeLimitMessage), navigableRange: nil))
                }, uniquingKeysWith: { first, _ in first })
            }

            var primaryResolver = TextQuoteAnchorBatchResolver(text: visibleText, revision: revision)
            var fallbackResolver: TextQuoteAnchorBatchResolver?
            var results: [ReviewAnnotationTarget: ResolvedAnnotationAnchor] = [:]
            results.reserveCapacity(inputs.count)

            for input in inputs {
                if Task.isCancelled {
                    return [:]
                }
                results[input.target] = resolveSingle(
                    anchor: input.anchor,
                    activeSurface: activeSurface,
                    primaryResolver: &primaryResolver,
                    fallbackSurface: fallbackSurface,
                    fallbackVisibleText: fallbackVisibleText,
                    fallbackResolver: &fallbackResolver,
                    revision: revision,
                    headings: headings
                )
            }
            return results
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func resolveSingle(
        anchor: TextQuoteAnchor,
        activeSurface: AnchorSurfaceKind,
        primaryResolver: inout TextQuoteAnchorBatchResolver,
        fallbackSurface: AnchorSurfaceKind?,
        fallbackVisibleText: String?,
        fallbackResolver: inout TextQuoteAnchorBatchResolver?,
        revision: String,
        headings: [HeadingAnchorSpan]
    ) -> ResolvedAnnotationAnchor {
        let resolution = primaryResolver.resolve(anchor)
        switch resolution {
        case .attached(let range):
            let locationLabel = activeHeadingTitle(at: range.location, in: headings)
            return ResolvedAnnotationAnchor(
                resolution: resolution,
                status: .attached(locationLabel: locationLabel),
                navigableRange: range
            )

        case .ambiguous(let ranges):
            return ResolvedAnnotationAnchor(
                resolution: resolution,
                status: .ambiguous(
                    matchCount: ranges.count,
                    detail: "Passage matches \(ranges.count) places in this revision. Select the intended passage to reattach."
                ),
                navigableRange: nil
            )

        case .missing:
            if anchor.surface != activeSurface,
               let fallbackSurface,
               fallbackSurface == anchor.surface,
               let fallbackVisibleText {
                if fallbackResolver == nil {
                    fallbackResolver = TextQuoteAnchorBatchResolver(
                        text: fallbackVisibleText,
                        revision: revision
                    )
                }
                if let fallbackResolution = fallbackResolver?.resolve(anchor),
                   case .attached = fallbackResolution {
                    let surfaceName = DocumentReviewFormatting.surfaceDisplayName(anchor.surface)
                    return ResolvedAnnotationAnchor(
                        resolution: .missing,
                        status: .missing(
                            detail: "Anchored in \(surfaceName). Switch views to jump there, or reattach here."
                        ),
                        navigableRange: nil
                    )
                }
            }
            return ResolvedAnnotationAnchor(
                resolution: .missing,
                status: .missing(detail: "Quoted passage was not found in this revision. Select a passage to reattach."),
                navigableRange: nil
            )
        }
    }

    private static func activeHeadingTitle(at offset: Int, in headings: [HeadingAnchorSpan]) -> String? {
        guard !headings.isEmpty else { return nil }
        var low = 0
        var high = headings.count - 1
        var matched: String?
        while low <= high {
            let mid = (low + high) / 2
            if headings[mid].location <= offset {
                matched = headings[mid].title
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return matched
    }
}
