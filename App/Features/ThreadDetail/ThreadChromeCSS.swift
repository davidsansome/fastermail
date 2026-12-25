import DesignSystem
import Foundation

extension ThreadHTMLDocumentBuilder {
    // MARK: - Thread Chrome CSS

    static func buildThreadChromeCSS(isDarkMode: Bool, isCompactWidth: Bool) -> String {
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
        .fm-avatar { position: relative; overflow: hidden; }
        .fm-avatar img { position: absolute; inset: 0; width: 100%; height: 100%; object-fit: cover; }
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
}
