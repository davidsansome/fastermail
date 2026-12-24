import DesignSystem
import Foundation
import HTMLRendering
import Security

// MARK: - Typed Thread Chrome Actions (`fastermail-action://`)

/// Typed user interaction intercepted from `fastermail-action://` links inside the single-WebView thread document.
enum ThreadWebAction: Sendable, Equatable {
    case toggleMessage(emailId: String)
    case toggleQuote(emailId: String)
    case toggleRecipients(emailId: String)
    case reply(emailId: String)
    case menu(emailId: String)
    case loadImages(emailId: String)
    case retryBody(emailId: String)
    case showTrackers(emailId: String)
    case toggleLightMode(emailId: String)
    case attachment(emailId: String, blobId: String)
    case editDraft(emailId: String)
    case discardDraft(emailId: String)
    case unsubscribe
}

// MARK: - Render Input & Output Models

struct ThreadHTMLBadge: Sendable, Equatable {
    let name: String
    let backgroundHex: String
    let textHex: String
}

struct ThreadAttachmentItem: Sendable, Equatable {
    let blobId: String
    let filename: String
    let byteCount: Int64
    let mimeType: String
    let isDownloaded: Bool
}

struct ThreadMessageRenderItem: Sendable, Equatable {
    let emailId: String
    let senderName: String
    let senderEmail: String
    let senderInitials: String
    let avatarBackgroundHex: String
    let avatarTextHex: String
    let recipientSummary: String
    let toDisplay: String?
    let ccDisplay: String?
    let receivedAt: Double
    let collapsedSnippet: String
    let isUnread: Bool
    let isPinned: Bool
    let isExpanded: Bool
    let canCollapse: Bool
    let bodyStatus: MessageBodyStatus
    let forceLightMode: Bool
    let showQuotedText: Bool
    let loadRemoteImages: Bool
    let htmlBody: String?
    let textBody: String?
    let preview: String
    let subject: String
    let hasReplyHeader: Bool
    let attachments: [ThreadAttachmentItem]
    var isRecipientsOpen: Bool = false
    var isDraft: Bool = false

    var bodyNote: String? {
        bodyStatus.note(hasPreview: !preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

struct ThreadDocumentRenderInput: Sendable, Equatable {
    let subject: String
    let labels: [ThreadHTMLBadge]
    var unsubscribeBannerTitle: String? = nil
    let isDarkMode: Bool
    let isCompactWidth: Bool
    let trackerBlockingEnabled: Bool
    let imageProxy: ImageProxy
    let messages: [ThreadMessageRenderItem]
}

struct RenderedThreadMessageMeta: Sendable, Equatable {
    let emailId: String
    let hasQuotedText: Bool
    let hasRemoteImages: Bool
    let blockedTrackerCount: Int
    let blockedDomains: [String]
    let supportsNativeDarkMode: Bool
    let anchorTexts: [String: [String]]
}

struct RenderedThreadDocument: Sendable, Equatable {
    let page: DatedHTML
    let actionNonce: String
    let contentSecurityPolicy: String
    let messageMeta: [String: RenderedThreadMessageMeta]
}

// MARK: - Single-WebView Thread HTML Document Builder

/// Builds a single self-contained, zero-JS HTML document representing an entire email thread
/// for Fastermail's Single-WebView Thread Architecture (`allowsContentJavaScript = false`).
///
/// Key properties:
/// - Strict `<meta http-equiv="Content-Security-Policy">` as the very first element in `<head>`.
/// - Every email body is sanitized via ``EmailBodyDocumentBuilder/renderForShadowDOM(_:)`` and isolated
///   inside Declarative Shadow DOM (`<template shadowrootmode="open">`) so email `<style>` rules never
///   leak into sibling messages or Fastermail chrome.
/// - All expand/collapse transitions (messages, quoted text, recipient details) run on pure CSS
///   `grid-template-rows: 0fr -> 1fr` animations toggled via synchronous `.defaultClient` JS helpers.
/// - Interactive chrome uses `fastermail-action://` links intercepted in `WKNavigationDelegate`.
enum ThreadHTMLDocumentBuilder {
    static let actionScheme = "fastermail-action"

    // MARK: - Document Rendering

    static func render(_ input: ThreadDocumentRenderInput) -> RenderedThreadDocument {
        #if DEBUG
        let totalStart = ThreadPerfLogger.nowNs()
        let signpostState = ThreadPerfLogger.signposter.beginInterval("ThreadHTMLDocumentBuilder.render")
        defer { ThreadPerfLogger.signposter.endInterval("ThreadHTMLDocumentBuilder.render", signpostState) }
        #endif

        let actionNonce = generateActionNonce()
        let anyWantsRemoteImages = input.messages.contains(where: { $0.loadRemoteImages })
        let allowRemoteProxy = input.imageProxy.rewriter != nil && anyWantsRemoteImages
        let allowDirectRemote = input.imageProxy.rewriter == nil && anyWantsRemoteImages
        let sanitizer = HTMLSanitizer(
            proxyBaseURL: allowRemoteProxy ? input.imageProxy.rewriter?.proxyBaseURL : nil,
            allowDirectRemoteImages: allowDirectRemote
        )
        let cspMetaTag = sanitizer.cspMetaTag

        var priorMessages: [PriorThreadMessage] = []
        priorMessages.reserveCapacity(input.messages.count)
        var messageMeta: [String: RenderedThreadMessageMeta] = [:]
        messageMeta.reserveCapacity(input.messages.count)
        var messageSections: [DatedHTML] = []
        messageSections.reserveCapacity(input.messages.count)

        #if DEBUG
        var expandedCount = 0
        var collapsedCount = 0
        var expandedBodyNs: UInt64 = 0
        var collapsedBodyNs: UInt64 = 0
        var sectionHTMLNs: UInt64 = 0
        var maxMsgBodyNs: UInt64 = 0
        var maxMsgExpanded = false
        var maxMsgBytes = 0
        var totalInputHTMLBytes = 0
        var totalInputTextBytes = 0
        #endif

        for item in input.messages {
            #if DEBUG
            let itemHTMLBytes = item.htmlBody?.utf8.count ?? 0
            let itemTextBytes = item.textBody?.utf8.count ?? 0
            totalInputHTMLBytes += itemHTMLBytes
            totalInputTextBytes += itemTextBytes
            let bodyStart = ThreadPerfLogger.nowNs()
            #endif

            let mainShadow: String
            let quotedShadow: String?
            let meta: RenderedThreadMessageMeta
            let isBodyHydrated: Bool
            if item.isExpanded {
                let rendered = renderSingleMessageShadowBodies(
                    item,
                    priorMessages: priorMessages,
                    isDarkMode: input.isDarkMode,
                    trackerBlockingEnabled: input.trackerBlockingEnabled,
                    imageProxy: input.imageProxy
                )
                mainShadow = rendered.mainShadowHTML
                quotedShadow = rendered.quotedShadowHTML
                meta = rendered.meta
                isBodyHydrated = !isAwaitingFullBody(item)
            } else {
                // Lazy expanded-only rendering: emit lightweight 1-line collapsed shell and skip
                // all HTML sanitization/dark-mode/quote-collapsing until lazily hydrated or tapped.
                mainShadow = ""
                quotedShadow = nil
                meta = RenderedThreadMessageMeta(
                    emailId: item.emailId,
                    hasQuotedText: false,
                    hasRemoteImages: false,
                    blockedTrackerCount: 0,
                    blockedDomains: [],
                    supportsNativeDarkMode: false,
                    anchorTexts: [:]
                )
                isBodyHydrated = false
            }

            #if DEBUG
            let bodyElapsed = ThreadPerfLogger.nowNs() - bodyStart
            if item.isExpanded {
                expandedCount += 1
                expandedBodyNs += bodyElapsed
            } else {
                collapsedCount += 1
                collapsedBodyNs += bodyElapsed
            }
            if bodyElapsed > maxMsgBodyNs {
                maxMsgBodyNs = bodyElapsed
                maxMsgExpanded = item.isExpanded
                maxMsgBytes = itemHTMLBytes + itemTextBytes
            }
            let sectionStart = ThreadPerfLogger.nowNs()
            #endif

            messageMeta[item.emailId] = meta
            messageSections.append(
                renderMessageSectionHTML(
                    item: item,
                    mainShadowHTML: mainShadow,
                    quotedShadowHTML: quotedShadow,
                    meta: meta,
                    isBodyHydrated: isBodyHydrated,
                    actionNonce: actionNonce,
                    imageProxy: input.imageProxy,
                isDarkMode: input.isDarkMode
                )
            )

            #if DEBUG
            sectionHTMLNs += ThreadPerfLogger.nowNs() - sectionStart
            #endif

            priorMessages.append(
                PriorThreadMessage(
                    id: item.emailId,
                    textBody: item.textBody,
                    htmlBody: item.htmlBody,
                    senderEmail: item.senderEmail,
                    subject: item.subject
                )
            )
        }

        #if DEBUG
        let assemblyStart = ThreadPerfLogger.nowNs()
        #endif
        let headerHTML = renderThreadHeaderHTML(
            subject: input.subject,
            labels: input.labels
        )
        let chromeCSS = buildThreadChromeCSS(isDarkMode: input.isDarkMode, isCompactWidth: input.isCompactWidth)
        let colorScheme = input.isDarkMode ? "dark" : "light"
        let rootClass = input.isCompactWidth ? "fm-thread fm-compact" : "fm-thread fm-regular"

        let page: DatedHTML = """
        <!DOCTYPE html>
        <html>
        <head>\(cspMetaTag)<meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no"><meta name="color-scheme" content="\(colorScheme)"><meta name="fm-document" content="\(actionNonce)"><style id="fastermail-thread-chrome">\(chromeCSS)</style></head>
        <body>
          <main class="\(rootClass)">
            \(headerHTML)
            <div class="fm-messages">
              \(lines: messageSections)
            </div>
          </main>
        </body>
        </html>
        """
        #if DEBUG
        let assemblyMs = ThreadPerfLogger.elapsedMs(since: assemblyStart)
        let totalMs = ThreadPerfLogger.elapsedMs(since: totalStart)
        let expandedMs = Double(expandedBodyNs) / 1_000_000.0
        let collapsedMs = Double(collapsedBodyNs) / 1_000_000.0
        let sectionMs = Double(sectionHTMLNs) / 1_000_000.0
        let maxMsgMs = Double(maxMsgBodyNs) / 1_000_000.0
        ThreadPerfLogger.logActive(
            stage: "html_builder_render",
            durationMs: totalMs,
            details: String(
                format: "msgs=%d expanded=%d collapsed=%d expandedBodyMs=%.1f collapsedBodyMs=%.1f maxMsgMs=%.1f maxMsgExpanded=%@ maxMsgBytes=%d sectionMs=%.1f assemblyMs=%.1f inHTMLBytes=%d inTextBytes=%d outHTMLBytes=%d isDark=%@",
                input.messages.count,
                expandedCount,
                collapsedCount,
                expandedMs,
                collapsedMs,
                maxMsgMs,
                maxMsgExpanded ? "true" : "false",
                maxMsgBytes,
                sectionMs,
                assemblyMs,
                totalInputHTMLBytes,
                totalInputTextBytes,
                page.undated.utf8.count,
                input.isDarkMode ? "true" : "false"
            )
        )
        #endif

        return RenderedThreadDocument(
            page: page,
            actionNonce: actionNonce,
            contentSecurityPolicy: sanitizer.contentSecurityPolicy,
            messageMeta: messageMeta
        )
    }

    /// Returns `true` when the message already has real HTML or plain-text body content cached.
    private static func hasActualBodyContent(_ item: ThreadMessageRenderItem) -> Bool {
        if let html = item.htmlBody, !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if let text = item.textBody, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
    }

    /// Returns `true` when the message's full body is still being fetched from the server and no
    /// actual HTML/text body exists yet. In this state we suppress the unformatted `preview`
    /// fallback so opening an uncached message never flashes plain-text preview that snaps into
    /// formatted HTML moments later. After a failure the preview is shown, with a note (`bodyNote`).
    static func isAwaitingFullBody(_ item: ThreadMessageRenderItem) -> Bool {
        item.bodyStatus == .loading && !hasActualBodyContent(item)
    }

    /// Renders a single message's Shadow DOM main & quoted bodies plus metadata (for both initial build
    /// and live in-place body updates via `updateMessageBodyJS`).
    static func renderSingleMessageShadowBodies(
        _ item: ThreadMessageRenderItem,
        priorMessages: [PriorThreadMessage],
        isDarkMode: Bool,
        trackerBlockingEnabled: Bool,
        imageProxy: ImageProxy
    ) -> (mainShadowHTML: String, quotedShadowHTML: String?, meta: RenderedThreadMessageMeta) {
        // Only a message that is all there may say that it has no content.
        let hasNothingToShow = item.bodyStatus != .complete && !hasActualBodyContent(item)
            && item.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isAwaitingFullBody(item) || hasNothingToShow {
            let emptyMeta = RenderedThreadMessageMeta(
                emailId: item.emailId,
                hasQuotedText: false,
                hasRemoteImages: false,
                blockedTrackerCount: 0,
                blockedDomains: [],
                supportsNativeDarkMode: false,
                anchorTexts: [:]
            )
            return ("", nil, emptyMeta)
        }

        let renderInput = EmailRenderInput(
            htmlBody: item.htmlBody,
            textBody: item.textBody,
            preview: item.preview,
            subject: item.subject,
            senderEmail: item.senderEmail,
            hasReplyHeader: item.hasReplyHeader,
            priorMessages: priorMessages,
            isDarkMode: isDarkMode,
            forceLightMode: item.forceLightMode,
            showQuotedText: false,
            trackerBlockingEnabled: trackerBlockingEnabled,
            loadRemoteImages: item.loadRemoteImages,
            imageProxyRewriter: imageProxy.rewriter
        )
        let shadow = EmailBodyDocumentBuilder.renderForShadowDOM(renderInput)
        let meta = RenderedThreadMessageMeta(
            emailId: item.emailId,
            hasQuotedText: shadow.hasQuotedText,
            hasRemoteImages: shadow.hasRemoteImages,
            blockedTrackerCount: shadow.blockedTrackerCount,
            blockedDomains: shadow.blockedDomains,
            supportsNativeDarkMode: shadow.supportsNativeDarkMode,
            anchorTexts: shadow.anchorTexts
        )
        return (shadow.mainShadowHTML, shadow.quotedShadowHTML, meta)
    }

    // MARK: - Action URL Parsing (Per-Render Nonce Validated)

    /// Parses a `fastermail-action://<nonce>/<verb>/<id>[/<extra>]` URL, rejecting any URL
    /// whose host does not match the current rendered document's cryptographic `expectedNonce`.
    static func parseActionURL(_ url: URL, expectedNonce: String) -> ThreadWebAction? {
        guard !expectedNonce.isEmpty,
              url.scheme?.lowercased() == actionScheme,
              let host = url.host,
              host.lowercased() == expectedNonce.lowercased(),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        // Split `percentEncodedPath` on `/` and decode each segment exactly once (no double-decoding).
        let segments = components.percentEncodedPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).removingPercentEncoding ?? String($0) }
        guard let verb = segments.first?.lowercased() else { return nil }
        let args = Array(segments.dropFirst())

        switch verb {
        case "toggle-message":
            guard let id = args.first, !id.isEmpty else { return nil }
            return .toggleMessage(emailId: id)
        case "toggle-quote":
            guard let id = args.first, !id.isEmpty else { return nil }
            return .toggleQuote(emailId: id)
        case "toggle-recipients":
            guard let id = args.first, !id.isEmpty else { return nil }
            return .toggleRecipients(emailId: id)
        case "reply":
            guard let id = args.first, !id.isEmpty else { return nil }
            return .reply(emailId: id)
        case "menu":
            guard let id = args.first, !id.isEmpty else { return nil }
            return .menu(emailId: id)
        case "load-images":
            guard let id = args.first, !id.isEmpty else { return nil }
            return .loadImages(emailId: id)
        case "retry-body":
            guard let id = args.first, !id.isEmpty else { return nil }
            return .retryBody(emailId: id)
        case "show-trackers":
            guard let id = args.first, !id.isEmpty else { return nil }
            return .showTrackers(emailId: id)
        case "toggle-light-mode":
            guard let id = args.first, !id.isEmpty else { return nil }
            return .toggleLightMode(emailId: id)
        case "attachment":
            guard args.count >= 2, !args[0].isEmpty, !args[1].isEmpty else { return nil }
            return .attachment(emailId: args[0], blobId: args[1])
        case "edit-draft":
            guard let id = args.first, !id.isEmpty else { return nil }
            return .editDraft(emailId: id)
        case "discard-draft":
            guard let id = args.first, !id.isEmpty else { return nil }
            return .discardDraft(emailId: id)
        case "unsubscribe":
            return .unsubscribe
        default:
            return nil
        }
    }

    // MARK: - Synchronous `.defaultClient` JS Helpers

    static func toggleMessageExpandedJS(
        emailId: String,
        expanded: Bool,
        isBodyLoading: Bool? = nil
    ) -> String {
        let idLit = jsStringLiteral(emailId)
        let flag = expanded ? "true" : "false"
        let loadingSnippet: String
        if let isBodyLoading {
            let loadingFlag = isBodyLoading ? "true" : "false"
            loadingSnippet = "el.classList.toggle('is-body-loading', \(loadingFlag));"
        } else {
            loadingSnippet = ""
        }
        return """
        (function() {
          var el = document.querySelector('[data-fm-email-id="' + CSS.escape(\(idLit)) + '"]');
          if (!el) return false;
          \(loadingSnippet)
          el.classList.toggle('is-expanded', \(flag));
          return true;
        })();
        """
    }

    static func toggleQuotedJS(emailId: String, expanded: Bool) -> String {
        let idLit = jsStringLiteral(emailId)
        let flag = expanded ? "true" : "false"
        return """
        (function() {
          var el = document.querySelector('[data-fm-email-id="' + CSS.escape(\(idLit)) + '"]');
          if (!el) return false;
          el.classList.toggle('is-quoted-open', \(flag));
          return true;
        })();
        """
    }

    static func toggleRecipientsJS(emailId: String, expanded: Bool) -> String {
        let idLit = jsStringLiteral(emailId)
        let flag = expanded ? "true" : "false"
        return """
        (function() {
          var el = document.querySelector('[data-fm-email-id="' + CSS.escape(\(idLit)) + '"]');
          if (!el) return false;
          el.classList.toggle('is-recipients-open', \(flag));
          return true;
        })();
        """
    }

    /// Renders the inner HTML for `.fm-banners` (what is missing of the body, remote-images banner and
    /// force-light pill; the tracker-blocked chip now lives inside the expandable Details drawer).
    /// Outside the email's shadow root and with the document's nonce, so an email can't stand in for it.
    static func renderBannersInnerHTML(
        for item: ThreadMessageRenderItem,
        actionNonce: String,
        meta: RenderedThreadMessageMeta,
        imageProxy: ImageProxy,
        isDarkMode: Bool
    ) -> String {
        let encodedId = encodeActionSegment(item.emailId)
        let loadRemoteImages = item.loadRemoteImages
        var banners: [String] = []
        if let note = item.bodyNote {
            let retry = item.bodyStatus.offersRetry
                ? "<a class=\"fm-banner-action\" role=\"button\" href=\"\(actionScheme)://\(actionNonce)/retry-body/\(encodedId)\">Try Again</a>"
                : ""
            banners.append("<div class=\"fm-banner fm-body-note\"><span>\(escapeHTML(note))</span>\(retry)</div>")
        }
        if meta.hasRemoteImages && !loadRemoteImages {
            let isUnavailable = imageProxy == .unavailable
            banners.append("""
            <div class="fm-banner">
              <span>\(isUnavailable ? "Image proxy unavailable" : "Remote images blocked")</span>
              <a class="fm-banner-action" href="\(actionScheme)://\(actionNonce)/load-images/\(encodedId)">\(isUnavailable ? "Load directly" : "Load images")</a>
            </div>
            """)
        } else if imageProxy == .unavailable && loadRemoteImages {
            // Holds the banner's line, so the message doesn't move up once the user has chosen.
            banners.append("<div class=\"fm-banner\"><span>Images loaded directly</span></div>")
        }
        if isDarkMode && item.forceLightMode {
            let pill = "<a class=\"fm-status-pill\" href=\"\(actionScheme)://\(actionNonce)/toggle-light-mode/\(encodedId)\">\(Self.sunIconSVG)<span>Light mode · Switch to dark</span></a>"
            banners.append("<div class=\"fm-status-pills\">\(pill)</div>")
        }
        return banners.joined(separator: "")
    }

    /// Renders the inner HTML for `.fm-detail-trackers` inside the expandable `Details` drawer
    /// for both initial document builds and in-place `updateMessageBodyJS` hydrations.
    static func renderTrackerChipInnerHTML(
        emailId: String,
        actionNonce: String,
        blockedTrackerCount: Int
    ) -> String {
        guard blockedTrackerCount > 0 else { return "" }
        let encodedId = encodeActionSegment(emailId)
        let trackerLabel = blockedTrackerCount == 1 ? "1 tracker blocked" : "\(blockedTrackerCount) trackers blocked"
        return "<a class=\"fm-status-pill\" href=\"\(actionScheme)://\(actionNonce)/show-trackers/\(encodedId)\">\(Self.shieldIconSVG)<span>\(escapeHTML(trackerLabel))</span></a>"
    }

    /// Renders the inner HTML for `.fm-attachments` for both initial document builds
    /// and in-place `updateMessageBodyJS` hydrations (avoiding full WebView reloads when
    /// uncached messages finish fetching and populate attachment metadata).
    static func renderAttachmentsInnerHTML(
        emailId: String,
        actionNonce: String,
        attachments: [ThreadAttachmentItem]
    ) -> String {
        guard !attachments.isEmpty else { return "" }
        let encodedId = encodeActionSegment(emailId)
        let countLabel = attachments.count == 1 ? "1 ATTACHMENT" : "\(attachments.count) ATTACHMENTS"
        let chips: String = attachments.map { att -> String in
            let encodedBlob = encodeActionSegment(att.blobId)
            let sizeText = formatBytes(att.byteCount)
            let check = att.isDownloaded ? " ✓" : ""
            return """
            <a class="fm-att-chip" href="\(actionScheme)://\(actionNonce)/attachment/\(encodedId)/\(encodedBlob)">
              <span class="fm-att-name">\(escapeHTML(att.filename))</span>
              <span class="fm-att-size">\(escapeHTML(sizeText))\(check)</span>
            </a>
            """
        }.joined(separator: "")
        return """
        <div class="fm-att-header">\(countLabel)</div>
        <div class="fm-att-strip">\(chips)</div>
        """
    }

    static func updateMessageBodyJS(
        emailId: String,
        mainBodyShadowHTML: String,
        quotedBodyShadowHTML: String?,
        hasQuotedText: Bool,
        showQuotedText: Bool,
        isForceLightCard: Bool,
        bannersInnerHTML: String? = nil,
        trackerChipInnerHTML: String? = nil,
        attachmentsInnerHTML: String? = nil,
        isBodyLoading: Bool = false,
        setExpanded: Bool? = nil
    ) -> String {
        let idLit = jsStringLiteral(emailId)
        let mainLit = jsStringLiteral(mainBodyShadowHTML)
        let quotedLit = jsStringLiteral(quotedBodyShadowHTML ?? "")
        let hasQuoteFlag = (hasQuotedText && quotedBodyShadowHTML != nil) ? "true" : "false"
        let openQuoteFlag = showQuotedText ? "true" : "false"
        let forceLightFlag = isForceLightCard ? "true" : "false"
        let isLoadingFlag = isBodyLoading ? "true" : "false"
        let hydratedAttr = isBodyLoading ? "0" : "1"
        let updateBannersSnippet: String
        if let bannersInnerHTML {
            let bannersLit = jsStringLiteral(bannersInnerHTML)
            updateBannersSnippet = """
            var bannersEl = el.querySelector('.fm-banners');
            if (bannersEl) { bannersEl.innerHTML = \(bannersLit); }
            """
        } else {
            updateBannersSnippet = ""
        }
        let updateTrackersSnippet: String
        if let trackerChipInnerHTML {
            let trackersLit = jsStringLiteral(trackerChipInnerHTML)
            updateTrackersSnippet = """
            var trackersEl = el.querySelector('.fm-detail-trackers');
            if (trackersEl) { trackersEl.innerHTML = \(trackersLit); }
            """
        } else {
            updateTrackersSnippet = ""
        }
        let updateAttachmentsSnippet: String
        if let attachmentsInnerHTML {
            let attachmentsLit = jsStringLiteral(attachmentsInnerHTML)
            updateAttachmentsSnippet = """
            var attEl = el.querySelector('.fm-attachments');
            if (attEl) { attEl.innerHTML = \(attachmentsLit); }
            """
        } else {
            updateAttachmentsSnippet = ""
        }
        let setExpandedSnippet: String
        if let setExpanded {
            let expandFlag = setExpanded ? "true" : "false"
            setExpandedSnippet = """
            if (\(expandFlag) && !wasExpanded) {
              void el.offsetHeight;
            }
            el.classList.toggle('is-expanded', \(expandFlag));
            """
        } else {
            setExpandedSnippet = ""
        }
        return """
        (function() {
          var el = document.querySelector('[data-fm-email-id="' + CSS.escape(\(idLit)) + '"]');
          if (!el) return false;
          // What is at the top of the screen stays there, whatever happens to the height of messages above.
          var sections = document.querySelectorAll('[data-fm-email-id]');
          var anchor = null;
          for (var i = 0; i < sections.length && !anchor; i++) {
            if (sections[i].getBoundingClientRect().bottom > 0) { anchor = sections[i]; }
          }
          var anchorTop = anchor ? anchor.getBoundingClientRect().top : 0;
          var wasLoading = el.classList.contains('is-body-loading');
          var wasExpanded = el.classList.contains('is-expanded');
          var mainHost = el.querySelector('.fm-body-host-main');
          if (mainHost) {
            var sr = mainHost.shadowRoot || mainHost.attachShadow({ mode: 'open' });
            sr.innerHTML = \(mainLit);
          }
          var card = el.querySelector('.fm-body-surface');
          if (card) {
            card.classList.toggle('is-force-light', \(forceLightFlag));
          }
          var quoteHost = el.querySelector('.fm-body-host-quote');
          if (quoteHost) {
            var qsr = quoteHost.shadowRoot || quoteHost.attachShadow({ mode: 'open' });
            qsr.innerHTML = \(quotedLit);
          }
          \(updateBannersSnippet)
          \(updateTrackersSnippet)
          \(updateAttachmentsSnippet)
          el.classList.toggle('has-quoted-text', \(hasQuoteFlag));
          el.classList.toggle('is-quoted-open', \(openQuoteFlag));
          el.classList.toggle('is-body-loading', \(isLoadingFlag));
          el.setAttribute('data-body-hydrated', '\(hydratedAttr)');
          if (wasLoading && !\(isLoadingFlag)) {
            el.classList.add('is-body-hydrated');
          }
          var loader = el.querySelector('.fm-body-loading');
          if (loader) loader.style.display = 'none';
          \(setExpandedSnippet)
          var moved = anchor ? anchor.getBoundingClientRect().top - anchorTop : 0;
          if (Math.abs(moved) > 1) { window.scrollBy(0, moved); }
          return true;
        })();
        """
    }

    /// Returns `[x, y, width, height]` in WebView viewport coordinates for anchoring a native `UIMenu`.
    static func menuButtonRectJS(emailId: String) -> String {
        let idLit = jsStringLiteral(emailId)
        return """
        (function() {
          var btn = document.querySelector('[data-fm-menu-id="' + CSS.escape(\(idLit)) + '"]');
          if (!btn) return null;
          var r = btn.getBoundingClientRect();
          return [r.left, r.top, r.width, r.height];
        })();
        """
    }

    /// Changes the page's dates and nothing else, so that the scroll position, selection and open messages stay.
    /// `texts` are in the order of the page. Emails can't be mistaken for it: they are in shadow roots.
    static func updateDatesJS(_ texts: [String]) -> String {
        """
        (function() {
          var texts = [\(texts.map(jsStringLiteral).joined(separator: ","))];
          var els = document.querySelectorAll('[data-fm-date]');
          if (els.length !== texts.length) return false;
          els.forEach(function(el, i) {
            if (el.textContent === texts[i]) return;
            // The text node stays, and with it a selection that reaches into it.
            if (el.firstChild) { el.firstChild.nodeValue = texts[i]; } else { el.textContent = texts[i]; }
          });
          return true;
        })();
        """
    }

    /// Scrolls the specified message into view cleanly.
    static func scrollToMessageJS(emailId: String, animated: Bool = false) -> String {
        let idLit = jsStringLiteral(emailId)
        let behavior = animated ? "smooth" : "auto"
        return """
        (function() {
          var el = document.querySelector('[data-fm-email-id="' + CSS.escape(\(idLit)) + '"]');
          if (!el) return false;
          el.scrollIntoView({ behavior: '\(behavior)', block: 'start' });
          return true;
        })();
        """
    }

    // MARK: - Private HTML Builders

    private static func renderThreadHeaderHTML(
        subject: String,
        labels: [ThreadHTMLBadge]
    ) -> String {
        let displaySubject = subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "(No subject)"
            : subject
        var labelsHTML = ""
        if !labels.isEmpty {
            let pills: String = labels.map { badge -> String in
                "<span class=\"fm-label-pill\" style=\"background:\(escapeAttr(badge.backgroundHex));color:\(escapeAttr(badge.textHex));\">\(escapeHTML(badge.name))</span>"
            }.joined(separator: "")
            labelsHTML = "<div class=\"fm-labels\">\(pills)</div>"
        }
        return """
        <header class="fm-thread-header">
          <h1 class="fm-subject">\(escapeHTML(displaySubject))</h1>
          \(labelsHTML)
        </header>
        """
    }

    private static func renderMessageSectionHTML(
        item: ThreadMessageRenderItem,
        mainShadowHTML: String,
        quotedShadowHTML: String?,
        meta: RenderedThreadMessageMeta,
        isBodyHydrated: Bool,
        actionNonce: String,
        imageProxy: ImageProxy,
        isDarkMode: Bool
    ) -> DatedHTML {
        let encodedId = encodeActionSegment(item.emailId)
        let escapedId = escapeAttr(item.emailId)

        var classes = ["fm-msg"]
        if item.isExpanded { classes.append("is-expanded") }
        if item.isUnread { classes.append("is-unread") }
        if item.isDraft { classes.append("is-draft") }
        if item.isExpanded && isAwaitingFullBody(item) { classes.append("is-body-loading") }
        if meta.hasQuotedText { classes.append("has-quoted-text") }
        if item.showQuotedText { classes.append("is-quoted-open") }
        if item.isRecipientsOpen { classes.append("is-recipients-open") }

        let avatarStyle = "background:\(escapeAttr(item.avatarBackgroundHex));color:\(escapeAttr(item.avatarTextHex));"
        let draftBadge = item.isDraft ? "<span class=\"fm-draft-badge\">Draft</span>" : ""
        let pinChip = item.isPinned ? "<span class=\"fm-pin-dot\" aria-label=\"Pinned\">\(Self.pinIconSVG)</span>" : ""
        let attIcon = item.attachments.isEmpty ? "" : "<span class=\"fm-att-dot\" aria-label=\"Has attachments\">\(Self.paperclipIconSVG)</span>"

        // Collapsed single-line header row (full 36px avatar clipped at bottom beneath next row)
        let collapsedHeader: DatedHTML = """
        <div class="fm-collapsed-header">
          <a class="fm-collapsed-link" href="\(actionScheme)://\(actionNonce)/toggle-message/\(encodedId)">
            <span class="fm-avatar fm-avatar-sm fm-collapsed-avatar" style="\(avatarStyle)">\(escapeHTML(item.senderInitials))</span>
            <span class="fm-collapsed-line">
              \(draftBadge)
              <span class="fm-sender">\(escapeHTML(item.senderName))</span>
              <span class="fm-snippet">\(escapeHTML(item.collapsedSnippet))</span>
              \(pinChip)\(attIcon)
              <span class="fm-time" data-fm-date>\(date: item.receivedAt, .compact)</span>
            </span>
          </a>
        </div>
        """

        // Expanded header + collapsible recipients drawer
        let senderToggleOpen = item.canCollapse
            ? "<a class=\"fm-expanded-toggle\" href=\"\(actionScheme)://\(actionNonce)/toggle-message/\(encodedId)\">"
            : "<div class=\"fm-expanded-toggle\">"
        let senderToggleClose = item.canCollapse ? "</a>" : "</div>"

        let recipientLineText = item.recipientSummary.isEmpty ? item.senderEmail : item.recipientSummary

        var detailRows: [DatedHTML] = []
        detailRows.append("<div class=\"fm-detail-row\"><span class=\"fm-detail-k\">From</span><span class=\"fm-detail-v\">\(escapeHTML(item.senderName)) &lt;\(escapeHTML(item.senderEmail))&gt;</span></div>")
        if let to = item.toDisplay, !to.isEmpty {
            detailRows.append("<div class=\"fm-detail-row\"><span class=\"fm-detail-k\">To</span><span class=\"fm-detail-v\">\(escapeHTML(to))</span></div>")
        }
        if let cc = item.ccDisplay, !cc.isEmpty {
            detailRows.append("<div class=\"fm-detail-row\"><span class=\"fm-detail-k\">Cc</span><span class=\"fm-detail-v\">\(escapeHTML(cc))</span></div>")
        }
        detailRows.append("<div class=\"fm-detail-row\"><span class=\"fm-detail-k\">Date</span><span class=\"fm-detail-v\" data-fm-date>\(date: item.receivedAt, .full)</span></div>")
        let trackerChipInner = renderTrackerChipInnerHTML(
            emailId: item.emailId,
            actionNonce: actionNonce,
            blockedTrackerCount: meta.blockedTrackerCount
        )
        detailRows.append("<div class=\"fm-detail-row fm-detail-trackers\">\(trackerChipInner)</div>")

        let expandedHeader: DatedHTML = """
        <div class="fm-expanded-header">
          <div class="fm-expanded-row">
            \(senderToggleOpen)
              <span class="fm-avatar fm-avatar-md" style="\(avatarStyle)">\(escapeHTML(item.senderInitials))</span>
              <span class="fm-expanded-meta">
                <span class="fm-expanded-top">
                  \(draftBadge)
                  <span class="fm-sender">\(escapeHTML(item.senderName))</span>
                  \(pinChip)
                </span>
                <span class="fm-recipient-line">\(escapeHTML(recipientLineText))</span>
              </span>
            \(senderToggleClose)
            <div class="fm-header-actions">
              <span class="fm-time" data-fm-date>\(date: item.receivedAt, .compact)</span>
              <a class="fm-icon-btn" href="\(actionScheme)://\(actionNonce)/reply/\(encodedId)" aria-label="Reply">\(Self.replyIconSVG)</a>
              <a class="fm-icon-btn fm-menu-btn" data-fm-menu-id="\(escapedId)" href="\(actionScheme)://\(actionNonce)/menu/\(encodedId)" aria-label="More actions">\(Self.ellipsisIconSVG)</a>
            </div>
          </div>
          <div class="fm-details-trigger-row">
            <a class="fm-details-btn" href="\(actionScheme)://\(actionNonce)/toggle-recipients/\(encodedId)">
              <span class="fm-details-show">Details ▾</span>
              <span class="fm-details-hide">Hide ▴</span>
            </a>
          </div>
          <div class="fm-recipients-wrap">
            <div class="fm-recipients-inner">
              <div class="fm-recipients-box">
                \(lines: detailRows)
              </div>
            </div>
          </div>
        </div>
        """

        // Status banners container (always present so `updateMessageBodyJS` can refresh in place)
        let bannersInner = renderBannersInnerHTML(
            for: item,
            actionNonce: actionNonce,
            meta: meta,
            imageProxy: imageProxy,
            isDarkMode: isDarkMode
        )
        let bannersHTML = "<div class=\"fm-banners\">\(bannersInner)</div>"

        // Draft action bar (Resume / Discard) when this message is a `$draft`
        let draftBarHTML = item.isDraft
            ? """
            <div class="fm-draft-bar">
              <span class="fm-draft-bar-label">Unsent draft</span>
              <div class="fm-draft-bar-actions">
                <a class="fm-draft-btn fm-draft-btn-primary" href="\(actionScheme)://\(actionNonce)/edit-draft/\(encodedId)">Resume</a>
                <a class="fm-draft-btn fm-draft-btn-destructive" href="\(actionScheme)://\(actionNonce)/discard-draft/\(encodedId)">Discard</a>
              </div>
            </div>
            """
            : ""

        // Body surface (Declarative Shadow DOM for main body + inline collapsible quoted body).
        // When `is-body-loading` is active, `.fm-body-skeleton` reserves subtle vertical rhythm and
        // fades in only after a 220ms CSS delay so fast fetches never flash loading chrome or raw
        // preview text before the formatted HTML arrives.
        let forceLightClass = (isDarkMode && item.forceLightMode) ? " is-force-light" : ""
        let quoteTemplateInner = quotedShadowHTML ?? ""
        let quotedBlockHTML = """
        <div class="fm-quote-section">
          <div class="fm-quote-wrap">
            <div class="fm-quote-inner">
              <div class="fm-body-host fm-body-host-quote"><template shadowrootmode="open">\(quoteTemplateInner)</template></div>
            </div>
          </div>
          <a class="fm-quote-btn" href="\(actionScheme)://\(actionNonce)/toggle-quote/\(encodedId)" aria-label="Toggle quoted text">
            <span class="fm-quote-dots">•••</span>
            <span class="fm-quote-hide">Hide quoted</span>
          </a>
        </div>
        """

        // Attachment chips container (always present so `updateMessageBodyJS` can hydrate in place)
        let attachmentsInner = renderAttachmentsInnerHTML(
            emailId: item.emailId,
            actionNonce: actionNonce,
            attachments: item.attachments
        )
        let attachmentsHTML = "<div class=\"fm-attachments\">\(attachmentsInner)</div>"

        let hydratedAttr = isBodyHydrated ? "1" : "0"
        return """
        <section class="\(classes.joined(separator: " "))" data-fm-email-id="\(escapedId)" data-body-hydrated="\(hydratedAttr)">
          \(collapsedHeader)
          \(expandedHeader)
          <div class="fm-body-wrap">
            <div class="fm-body-inner">
              <div class="fm-divider"></div>
              \(draftBarHTML)
              \(bannersHTML)
              <div class="fm-body-surface\(forceLightClass)">
                <div class="fm-body-skeleton" aria-hidden="true">
                  <span class="fm-skel-line fm-skel-l1"></span>
                  <span class="fm-skel-line fm-skel-l2"></span>
                  <span class="fm-skel-line fm-skel-l3"></span>
                </div>
                <div class="fm-body-host fm-body-host-main"><template shadowrootmode="open">\(mainShadowHTML)</template></div>
              </div>
              \(quotedBlockHTML)
              \(attachmentsHTML)
            </div>
          </div>
        </section>
        """
    }

    // MARK: - Thread Chrome CSS

    private static func buildThreadChromeCSS(isDarkMode: Bool, isCompactWidth: Bool) -> String {
        let bgPrimary = isDarkMode ? ThemePalette.Tokens.backgroundPrimary.dark.hexString : ThemePalette.Tokens.backgroundPrimary.light.hexString
        let bgSecondary = isDarkMode ? ThemePalette.Tokens.backgroundSecondary.dark.hexString : ThemePalette.Tokens.backgroundSecondary.light.hexString
        let bgElevated = isDarkMode ? "#14171D" : ThemePalette.Tokens.backgroundElevated.light.hexString
        let textPrimary = isDarkMode ? ThemePalette.Tokens.textPrimary.dark.hexString : ThemePalette.Tokens.textPrimary.light.hexString
        let textSecondary = isDarkMode ? ThemePalette.Tokens.textSecondary.dark.hexString : ThemePalette.Tokens.textSecondary.light.hexString
        let textTertiary = isDarkMode ? ThemePalette.Tokens.textTertiary.dark.hexString : ThemePalette.Tokens.textTertiary.light.hexString
        let accent = isDarkMode ? ThemePalette.Tokens.accent.dark.hexString : ThemePalette.Tokens.accent.light.hexString
        let borderSubtle = isDarkMode ? "rgba(255, 255, 255, 0.10)" : ThemePalette.Tokens.borderSubtle.light.hexString
        let cardBorderWidth = isDarkMode ? "1px" : "0.5px"
        let separator = isDarkMode ? "rgba(255, 255, 255, 0.09)" : ThemePalette.Tokens.separator.light.hexString
        let pinHighlight = isDarkMode ? ThemePalette.Tokens.pinHighlight.dark.hexString : ThemePalette.Tokens.pinHighlight.light.hexString
        let draftBg = isDarkMode ? "rgba(255, 107, 107, 0.18)" : "rgba(217, 48, 37, 0.12)"
        let draftText = isDarkMode ? "#ff7b7b" : "#c5221f"
        let draftBorder = isDarkMode ? "rgba(255, 107, 107, 0.35)" : "rgba(217, 48, 37, 0.25)"
        let skeletonBar = isDarkMode ? "rgba(255, 255, 255, 0.08)" : "rgba(0, 0, 0, 0.07)"

        let cardLayoutCSS = isCompactWidth
            ? """
            .fm-messages { display: flex; flex-direction: column; gap: 0; }
            .fm-msg {
              background: \(bgElevated);
              border-top: \(cardBorderWidth) solid \(borderSubtle);
              border-top-left-radius: 10px;
              border-top-right-radius: 10px;
              margin: 0;
              overflow: hidden;
            }
            .fm-msg:last-child {
              border-bottom: \(cardBorderWidth) solid \(borderSubtle);
            }
            """
            : """
            .fm-messages { display: flex; flex-direction: column; gap: 0; padding: 0 16px; }
            .fm-msg {
              background: \(bgElevated);
              border: \(cardBorderWidth) solid \(borderSubtle);
              border-bottom: none;
              border-top-left-radius: 12px;
              border-top-right-radius: 12px;
              overflow: hidden;
            }
            .fm-msg:last-child {
              border-bottom: \(cardBorderWidth) solid \(borderSubtle);
              border-bottom-left-radius: 12px;
              border-bottom-right-radius: 12px;
            }
            """

        return """
        *, *::before, *::after { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
        html, body {
          margin: 0;
          padding: 0;
          background: \(bgPrimary);
          color: \(textPrimary);
          font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
          font-size: 15px;
          line-height: 1.45;
          -webkit-text-size-adjust: 100%;
        }
        a { color: inherit; text-decoration: none; }
        .fm-thread { padding-bottom: 32px; }
        .fm-thread-header { padding: 14px 16px 12px; }
        .fm-subject {
          margin: 0;
          font-size: 20px;
          font-weight: 700;
          line-height: 1.28;
          color: \(textPrimary);
          word-wrap: break-word;
        }
        .fm-labels { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 8px; }
        .fm-label-pill {
          font-size: 12px;
          font-weight: 600;
          padding: 2px 8px;
          border-radius: 6px;
          line-height: 1.4;
        }
        .fm-unsub-banner {
          display: flex;
          align-items: center;
          justify-content: space-between;
          gap: 10px;
          margin-top: 10px;
          padding: 8px 12px;
          border-radius: 10px;
          background: \(bgSecondary);
          border: 0.5px solid \(borderSubtle);
          font-size: 13px;
          color: \(textSecondary);
        }
        .fm-unsub-btn {
          font-weight: 600;
          color: \(accent);
          white-space: nowrap;
        }
        \(cardLayoutCSS)
        .fm-msg.is-unread {
          border-top-color: \(accent);
        }

        /* Collapsed 1-Line Header (full 36px avatar clipped at bottom edge) */
        .fm-collapsed-header { display: block; height: 42px; overflow: hidden; }
        .fm-msg.is-expanded .fm-collapsed-header { display: none; }
        .fm-collapsed-link {
          display: flex;
          align-items: flex-start;
          gap: 10px;
          padding: 0 16px;
          height: 42px;
          overflow: hidden;
        }
        .fm-collapsed-avatar {
          margin-top: 9px;
        }
        .fm-collapsed-line {
          flex: 1;
          min-width: 0;
          height: 42px;
          display: flex;
          align-items: center;
          gap: 8px;
          white-space: nowrap;
        }
        .fm-collapsed-line .fm-sender {
          flex-shrink: 0;
          max-width: 44%;
        }
        .fm-collapsed-line .fm-snippet {
          flex: 1;
          min-width: 0;
        }
        .fm-sender {
          font-size: 15px;
          font-weight: 600;
          color: \(textPrimary);
          overflow: hidden;
          text-overflow: ellipsis;
          white-space: nowrap;
        }
        .fm-msg.is-unread .fm-sender { font-weight: 700; }
        .fm-time {
          margin-left: auto;
          font-size: 12px;
          color: \(textTertiary);
          white-space: nowrap;
          flex-shrink: 0;
        }
        .fm-collapsed-line .fm-time {
          margin-left: 0;
        }
        .fm-snippet {
          font-size: 14px;
          color: \(textSecondary);
          overflow: hidden;
          text-overflow: ellipsis;
          white-space: nowrap;
        }
        .fm-pin-dot { color: \(pinHighlight); display: inline-flex; align-items: center; flex-shrink: 0; }
        .fm-att-dot { color: \(textTertiary); display: inline-flex; align-items: center; flex-shrink: 0; }
        .fm-draft-badge {
          display: inline-flex;
          align-items: center;
          flex-shrink: 0;
          padding: 1px 6px;
          border-radius: 5px;
          background: \(draftBg);
          border: 0.5px solid \(draftBorder);
          color: \(draftText);
          font-size: 11px;
          font-weight: 700;
          letter-spacing: 0.01em;
          line-height: 1.4;
        }
        .fm-draft-bar {
          display: flex;
          align-items: center;
          justify-content: space-between;
          gap: 10px;
          margin: 0 16px 12px;
          padding: 8px 12px;
          border-radius: 10px;
          background: \(draftBg);
          border: 0.5px solid \(draftBorder);
        }
        .fm-draft-bar-label {
          font-size: 13px;
          font-weight: 600;
          color: \(draftText);
        }
        .fm-draft-bar-actions {
          display: flex;
          align-items: center;
          gap: 8px;
          flex-shrink: 0;
        }
        .fm-draft-btn {
          display: inline-flex;
          align-items: center;
          justify-content: center;
          padding: 5px 12px;
          border-radius: 999px;
          font-size: 13px;
          font-weight: 600;
          line-height: 1.2;
        }
        .fm-draft-btn-primary {
          background: \(accent);
          color: #ffffff;
        }
        .fm-draft-btn-destructive {
          background: \(bgSecondary);
          border: 0.5px solid \(draftBorder);
          color: \(draftText);
        }
        .fm-status-pill {
          display: inline-flex;
          align-items: center;
          gap: 5px;
          font-size: 12px;
          font-weight: 600;
          color: \(textSecondary);
          background: \(bgSecondary);
          border: 0.5px solid \(borderSubtle);
          border-radius: 999px;
          padding: 4px 10px;
        }

        /* Avatars (unified size across collapsed and expanded states) */
        .fm-avatar {
          display: inline-flex;
          align-items: center;
          justify-content: center;
          width: 36px;
          height: 36px;
          border-radius: 50%;
          font-size: 13px;
          font-weight: 700;
          flex-shrink: 0;
          letter-spacing: -0.02em;
        }
        .fm-avatar-sm, .fm-avatar-md { width: 36px; height: 36px; font-size: 13px; }

        /* Expanded Header */
        .fm-expanded-header { display: none; padding: 12px 16px 8px; }
        .fm-msg.is-expanded .fm-expanded-header { display: block; }
        .fm-expanded-row { display: flex; align-items: center; gap: 10px; }
        .fm-expanded-toggle {
          display: flex;
          align-items: center;
          gap: 10px;
          flex: 1;
          min-width: 0;
        }
        .fm-expanded-meta { flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 1px; }
        .fm-expanded-top { display: flex; align-items: center; gap: 5px; }
        .fm-recipient-line {
          font-size: 13px;
          color: \(textSecondary);
          overflow: hidden;
          text-overflow: ellipsis;
          white-space: nowrap;
        }
        .fm-header-actions {
          display: flex;
          align-items: center;
          gap: 4px;
          flex-shrink: 0;
        }
        .fm-icon-btn {
          display: inline-flex;
          align-items: center;
          justify-content: center;
          min-width: 34px;
          min-height: 34px;
          border-radius: 17px;
          color: \(textSecondary);
          font-size: 15px;
          font-weight: 600;
          letter-spacing: 0.5px;
        }
        .fm-details-trigger-row { padding-left: 46px; margin-top: 2px; }
        .fm-details-btn {
          display: inline-block;
          font-size: 12px;
          font-weight: 600;
          color: \(accent);
          padding: 2px 0;
        }
        .fm-details-hide { display: none; }
        .fm-msg.is-recipients-open .fm-details-show { display: none; }
        .fm-msg.is-recipients-open .fm-details-hide { display: inline; }

        /* Recipients Drawer (pure CSS grid transition) */
        .fm-recipients-wrap {
          display: grid;
          grid-template-rows: 0fr;
          transition: grid-template-rows 0.22s cubic-bezier(0.2, 0.9, 0.3, 1);
        }
        .fm-msg.is-recipients-open .fm-recipients-wrap { grid-template-rows: 1fr; }
        .fm-recipients-inner { overflow: hidden; min-height: 0; }
        .fm-recipients-box {
          margin-top: 8px;
          padding: 10px 12px;
          border-radius: 10px;
          background: \(bgSecondary);
          font-size: 13px;
          display: flex;
          flex-direction: column;
          gap: 4px;
        }
        .fm-detail-row { display: flex; gap: 8px; }
        .fm-detail-trackers { padding-top: 4px; }
        .fm-detail-trackers:empty { display: none; padding: 0; }
        .fm-detail-k { color: \(textTertiary); min-width: 40px; flex-shrink: 0; }
        .fm-detail-v { color: \(textPrimary); word-break: break-word; }

        /* Collapsible Message Body (pure CSS grid transition — 60/120fps, zero height jump) */
        .fm-body-wrap {
          display: grid;
          grid-template-rows: 0fr;
          opacity: 0;
          visibility: hidden;
          transition: grid-template-rows 0.28s cubic-bezier(0.2, 0.9, 0.3, 1), opacity 0.2s ease, visibility 0s linear 0.28s;
        }
        .fm-msg.is-expanded .fm-body-wrap {
          grid-template-rows: 1fr;
          opacity: 1;
          visibility: visible;
          transition: grid-template-rows 0.28s cubic-bezier(0.2, 0.9, 0.3, 1), opacity 0.2s ease, visibility 0s linear 0s;
        }
        .fm-body-inner { overflow: hidden; min-height: 0; }
        .fm-divider {
          height: 0.5px;
          background: \(separator);
          margin: 4px 16px 12px;
        }
        .fm-banners { padding: 0 16px 10px; display: flex; flex-direction: column; gap: 8px; }
        .fm-banners:empty { display: none; padding: 0; }
        .fm-banner {
          display: flex;
          align-items: center;
          justify-content: space-between;
          padding: 8px 12px;
          border-radius: 8px;
          background: \(bgSecondary);
          border: 0.5px solid \(borderSubtle);
          font-size: 13px;
          color: \(textSecondary);
        }
        .fm-banner-action { color: \(accent); font-weight: 600; }
        /* Follows the text size setting, and wraps when that is large. */
        .fm-body-note { font: -apple-system-footnote; flex-wrap: wrap; gap: 0 12px; min-height: 44px; }
        .fm-body-note span { flex: 1 1 12em; }
        .fm-body-note .fm-banner-action {
          display: inline-flex;
          align-items: center;
          min-height: 44px;
          margin: -8px 0;
        }
        /* A message opened again after a failure starts afresh. */
        .fm-msg.is-body-loading .fm-body-note { display: none; }
        .fm-status-pills { display: flex; flex-wrap: wrap; gap: 6px; }
        .fm-body-skeleton { display: none; }
        .fm-msg.is-body-loading .fm-body-host-main { display: none; }
        .fm-msg.is-body-loading .fm-body-skeleton {
          display: flex;
          flex-direction: column;
          gap: 10px;
          padding: 6px 0 18px;
          opacity: 0;
          animation: fm-skel-fade-in 0.22s ease 0.22s forwards;
        }
        .fm-skel-line {
          display: block;
          height: 12px;
          border-radius: 6px;
          background: \(skeletonBar);
          animation: fm-skel-pulse 1.4s ease-in-out 0.44s infinite;
        }
        .fm-skel-l1 { width: 88%; }
        .fm-skel-l2 { width: 72%; }
        .fm-skel-l3 { width: 48%; }
        @keyframes fm-skel-fade-in {
          from { opacity: 0; }
          to { opacity: 1; }
        }
        @keyframes fm-skel-pulse {
          0%, 100% { opacity: 1; }
          50% { opacity: 0.45; }
        }
        @keyframes fm-body-reveal {
          from { opacity: 0; }
          to { opacity: 1; }
        }
        .fm-msg.is-body-hydrated .fm-body-host-main {
          animation: fm-body-reveal 0.14s ease-out;
        }
        @media (prefers-reduced-motion: reduce) {
          .fm-msg.is-body-loading .fm-body-skeleton {
            animation: none;
            opacity: 1;
          }
          .fm-skel-line,
          .fm-msg.is-body-hydrated .fm-body-host-main {
            animation: none;
          }
        }
        .fm-body-surface {
          padding: 0 16px 14px;
          contain: layout paint;
          isolation: isolate;
          position: relative;
        }
        .fm-body-surface.is-force-light {
          margin: 0 16px 14px;
          padding: 12px;
          border-radius: 10px;
          background: #ffffff;
          border: 0.5px solid \(borderSubtle);
        }
        .fm-body-host {
          display: block;
          width: 100%;
          overflow-x: auto;
          -webkit-overflow-scrolling: touch;
        }

        /* Inline Collapsible Quoted Text (pure CSS grid transition + 36pt/44pt pill) */
        .fm-quote-section { display: none; padding: 0 16px 14px; }
        .fm-msg.has-quoted-text .fm-quote-section { display: block; }
        .fm-quote-wrap {
          display: grid;
          grid-template-rows: 0fr;
          opacity: 0;
          transition: grid-template-rows 0.28s cubic-bezier(0.2, 0.9, 0.3, 1), opacity 0.2s ease;
        }
        .fm-msg.is-quoted-open .fm-quote-wrap {
          grid-template-rows: 1fr;
          opacity: 1;
          margin-bottom: 10px;
        }
        .fm-quote-inner {
          overflow: hidden;
          min-height: 0;
          contain: layout paint;
          isolation: isolate;
          position: relative;
        }
        .fm-quote-btn {
          display: inline-flex;
          align-items: center;
          justify-content: center;
          gap: 6px;
          min-width: 56px;
          min-height: 36px;
          padding: 0 16px;
          border-radius: 999px;
          background: \(bgSecondary);
          border: 0.5px solid \(borderSubtle);
          color: \(textSecondary);
          font-size: 13px;
          font-weight: 600;
          margin: 4px 0;
        }
        .fm-quote-dots { letter-spacing: 1px; font-size: 14px; }
        .fm-quote-hide { display: none; }
        .fm-msg.is-quoted-open .fm-quote-hide { display: inline; }

        /* Attachments Strip */
        .fm-attachments { padding: 4px 16px 16px; }
        .fm-attachments:empty { display: none; padding: 0; }
        .fm-att-header {
          font-size: 11px;
          font-weight: 700;
          letter-spacing: 0.04em;
          color: \(textTertiary);
          margin-bottom: 8px;
        }
        .fm-att-strip {
          display: flex;
          flex-wrap: nowrap;
          overflow-x: auto;
          gap: 8px;
          -webkit-overflow-scrolling: touch;
        }
        .fm-att-chip {
          display: inline-flex;
          flex-direction: column;
          gap: 2px;
          padding: 8px 12px;
          border-radius: 10px;
          background: \(bgSecondary);
          border: 0.5px solid \(borderSubtle);
          max-width: 220px;
          flex-shrink: 0;
        }
        .fm-att-name {
          font-size: 13px;
          font-weight: 600;
          color: \(textPrimary);
          overflow: hidden;
          text-overflow: ellipsis;
          white-space: nowrap;
        }
        .fm-att-size { font-size: 11px; color: \(textTertiary); }
        """
    }

    // MARK: - Monochrome Inline SVG Icons (trusted thread chrome only)

    private static let replyIconSVG = """
    <svg width="17" height="17" viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M8 5L3 10l5 5"/><path d="M3 10h8.5a5.5 5.5 0 0 1 5.5 5.5V16"/></svg>
    """

    private static let ellipsisIconSVG = """
    <svg width="17" height="17" viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><circle cx="4.5" cy="10" r="1.5"/><circle cx="10" cy="10" r="1.5"/><circle cx="15.5" cy="10" r="1.5"/></svg>
    """

    private static let pinIconSVG = """
    <svg width="12" height="12" viewBox="0 0 20 20" fill="currentColor" aria-hidden="true"><path d="M10 2.5l2.3 4.7 5.2.7-3.8 3.7.9 5.2-4.6-2.4-4.6 2.4.9-5.2L2.5 7.9l5.2-.7L10 2.5z"/></svg>
    """

    private static let paperclipIconSVG = """
    <svg width="13" height="13" viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M14.5 6.5l-6.3 6.3a2.2 2.2 0 1 1-3.1-3.1l7.1-7.1a3.6 3.6 0 1 1 5.1 5.1l-7.1 7.1a5 5 0 0 1-7.1-7.1l6.4-6.4"/></svg>
    """

    private static let shieldIconSVG = """
    <svg width="13" height="13" viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M10 2.5l6 2.5v4.5c0 4-2.6 6.8-6 8-3.4-1.2-6-4-6-8V5l6-2.5z"/></svg>
    """

    private static let sunIconSVG = """
    <svg width="13" height="13" viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" aria-hidden="true"><circle cx="10" cy="10" r="3.5"/><path d="M10 2.5v2M10 15.5v2M2.5 10h2M15.5 10h2M4.7 4.7l1.4 1.4M13.9 13.9l1.4 1.4M15.3 4.7l-1.4 1.4M6.1 13.9l-1.4 1.4"/></svg>
    """

    // MARK: - Escaping & Formatting Helpers

    private static func generateActionNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return String(format: "%016llx%016llx", UInt64.random(in: 0...UInt64.max), UInt64.random(in: 0...UInt64.max))
    }

    private static func encodeActionSegment(_ raw: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }

    static func escapeHTML(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func escapeAttr(_ raw: String) -> String {
        escapeHTML(raw)
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    static func jsStringLiteral(_ raw: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [raw], options: []),
           let jsonArray = String(data: data, encoding: .utf8),
           jsonArray.count >= 2 {
            // Strip surrounding `[` and `]` to obtain a valid JSON/JS double-quoted string literal.
            return String(jsonArray.dropFirst().dropLast())
        }
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: max(0, bytes))
    }
}
