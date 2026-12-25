# Email Rendering, Security, Attachments & Quoted Reply Collapsing

Untrusted HTML email is one of the highest-risk surfaces in any mail client. Fastermail processes every email off the main thread through a pure-Swift defense-in-depth pipeline (`Packages/HTMLRendering`) before anything ever reaches WebKit.

---

## HTML Rendering & Security Pipeline (`Packages/HTMLRendering`)

Executed inside `EmailBodyDocumentBuilder.renderForShadowDOM(_:)` (`App/Features/ThreadDetail/EmailHTMLHelpers.swift`) on a background `Task.detached(priority: .userInitiated)`:

```text
Raw Email HTML / Plain Text
  │
  ├─► 1. QuotedTextCollapser          (trailing-only Option A collapse when !showQuotedText)
  ├─► 2. Base Layout CSS Injection    (responsive img/table, typography, blockquote styling)
  ├─► 3. HTMLSanitizer                (HTMLTokenizer-based allowlist, mXSS & CSS escape defense, CSP-first <head>)
  ├─► 4. TrackerStripper              (known tracker domains + 1x1/2x2/hidden/opacity:0 spy pixels)
  ├─► 5. CIDSchemeHandler rewriting   (cid: → fastermail-cid: safe custom scheme)
  ├─► 6. ImageProxyRewriter           (remote images → HMAC-signed Worker /img URLs, never re-signing untrusted /img URLs)
  ├─► 7. DarkModeStyler               (preserves native @media dark CSS; injects non-destructive adaptation using ThemePalette tokens; respects per-email forceLightMode)
  └─► 8. WebViewPool                  (sandboxed WKWebView, JS disabled, nonPersistent store, fail-closed WKContentRuleList)
```

### Key Hardening Guarantees (Verified by 54 Unit Tests)
- **Pure-Swift HTML5 Tokenizer (`HTMLTokenizer.swift`):** Handles single/double/unquoted/boolean attributes, quoted values containing `>` or `/`, raw-text elements (`<script>`, `<style>`, `<iframe>`, `<title>`, `<textarea>`), foreign-content roots (`<svg>`, `<math>`), and entity decoding (including legacy semicolon-less numeric entities like `&#106avascript:`).
- **mXSS & Active Content Stripping (`HTMLSanitizer.swift`):**
  - Strips `<script>`, `<iframe>`, `<object>`, `<embed>`, `<form>`, `<base>`, `<meta http-equiv="refresh">`, `<link rel="stylesheet">`, `ping`, `on*` event handlers, and `<svg>`/`<math>` foreign-content mXSS vectors.
  - Blocks `javascript:`, `vbscript:`, entity/control-char-obfuscated URLs, and `data:text/html`.
  - Strips CSS `@import` (including comment and hex-escape bypasses), `expression()`, dangerous `url()`, and blocks CSS escape breakouts into `</style>`.
  - **Canonical CSP-first `<head>`:** Always emits `<!DOCTYPE html>` and prepends the strict Content-Security-Policy `<meta>` as the **very first element inside `<head>`** even when author HTML puts content before `<head>`.
- **Fail-Closed `WebViewPool.swift` & `ContentRuleListBuilder.swift`:**
  - Pre-warms sandboxed `WKWebView` instances with `WKWebsiteDataStore.nonPersistent()` and JavaScript completely disabled (`allowsContentJavaScript = false`).
  - Installs a compiled default-deny `WKContentRuleList` allowing only `about:`, `fastermail-cid:`, raster `data:` URIs, and the configured image proxy host. **Fail-closed:** `WebViewPool` queues HTML loads until the `WKContentRuleList` finishes compiling and installing—never loading untrusted HTML without active network blocking.
  - Recovers cleanly on WebKit content-process termination (`webViewWebContentProcessDidTerminate`).
- **Tracker Protection (`TrackerStripper.swift`):**
  - Strips known tracker domains and heuristic spy pixels (`1x1`, `2x2`, `display:none`, `opacity:0`, `/open`, `/pixel`, `/track`, `/beacon`) across `<img src>`, `srcset`, `background`, `poster`, and `<input src>`.
  - Domains that also host real pictures (such as `cdn.` and `images.` hosts) are only blocked when the image itself looks like a pixel.
  - Reports blocked count and deduplicated domains, displayed cleanly inside the message **Details** drawer with a compact popover (`TrackerBlockedPillView`).
- **Stateless Image Proxy (`ImageProxyRewriter.swift`):**
  - Rewrites safe remote image URLs, including CSS backgrounds, to `GET /img?did=<deviceId>&u=<base64url>&exp=<nextWeekBucket>&sig=<hmac>` using `HMAC-SHA256(deviceKey, "v1|" + u + "|" + exp)`.
  - Uses weekly expiry buckets (`exp` pinned to next-week boundary, >= 7d / <= 14d) so Cloudflare `caches.default` gets high cache hit rates across reloads.
  - **Never passes through attacker-supplied `/img` URLs:** unwraps or strips inbound `/img` URLs before tracker checks and re-signs only verified safe targets.
#### Checks read what WebKit reads
A Swift `String` compares whole characters and canonical equivalents, WebKit reads code points. A combining mark, variation selector or ZWJ after a delimiter, or a U+0600 before one, hides it from `contains`, `hasPrefix`, `hasSuffix`, `split`, `firstIndex` and `range(of:)` without `.literal` or with `.regularExpression`. Anything that decides what may stay must compare bytes or Unicode scalars (`containsBytes`, `hasBytePrefix`, `unicodeScalars`) or use `NSRegularExpression` (`hasMatch(of:)`). `HTMLCodePointTests` covers this.

**CSS has one reading, `CSSTokenizer`** (CSS Syntax 3 §4.3). Sanitizing, holding back images, `cid:` rewriting, tracker styles and the dark mode rewrite all decide by its tokens, never by searching the text: scanners with rules of their own disagreed about where a string or URL ends, and hid addresses from each other. A new step must use it too. It fails closed: a bad URL, or a bad string where an address is read, becomes `none`, as does an address function with a `var()` in it, and a held-back declaration that isn't plain goes. Where sanitizing removes something, it leaves an empty comment unless the two sides can't join: a byte test misses that `\75 ` ends in a space that belongs to the escape.

**No `<!--` stays in a `<style>`**, where it might open a comment if the text were ever read as HTML. Word, Outlook and many newsletter tools wrap whole sheets in `<!--` and `-->`, which CSS passes over between rules, so those are removed and the rules stay. Inside a rule or an `@media` block a marker makes the rule invalid, and must go on doing so: a `<!--` there becomes a `-->`. A sheet with one in a string or URL, or written with escapes, is dropped.

**What an attribute can load is written down once**, in `HTMLSanitizer.filter(_:of:css:keeps:)`, for sanitizing, holding back images and the last check. It goes by what is known to be harmless: images (`src`, `srcset`, `poster`, `background`) and `style` are checked, and any other attribute naming a remote address is removed, images on or off, unless it is in `inertAttributes`, `data-`, `aria-` or `xmlns`, or is the `href` of an `<a>` or `<area>`. `<style>` keeps only `type`, `media`, `title` and `id`. A step that reads attributes must take them from `HTMLToken.element`, which covers raw text elements like `<style>` too.

**The finished document is checked once more** (`HTMLSanitizer.enforcingPolicy`), because later steps rewrite it: making a shadow root's style from `<body>`'s attributes, say, can turn harmless text into a live `url()`. A `<style>`, `style` or other attribute that could still load something the policy forbids is dropped. It judges tokens, never whether sanitizing again would write the same text: a leftover comment must not cost ordinary mail a style sheet. It runs at the end of `HTMLRenderingPipeline.render`, in `extractShadowRootFragment` and in the app's path without tracker stripping; a new way for HTML to leave must run it. With the proxy on, CSS addresses are not rewritten and it is the CSP that blocks direct ones.

With images off, `hasRemoteImages` says whether holding back or the last check took a remote address away. `FinishedDocumentTests` fuzzes all of this in every setting, and checks that the last check takes nothing from CSS as mail tools write it.

#### Speed
Every message passes through the tokenizer several times: each step takes a string and returns one, so that it reads exactly what the step before wrote. Don't hand tokens from one step to the next without showing that they equal `tokenize(serialize(tokens))` (they don't in general: dropping a comment leaves two text tokens that are read back as one). The cost is kept down instead:

- `HTMLTokenizer` works on UTF-8 bytes; everything that delimits anything is ASCII.
- CSS sanitizing, `cid:` rewriting and quote detection first look for bytes they can't act without (a `\`, an `@`, a `:`), since most text has none and `String` searches and `NSRegularExpression` are slow. Such a shortcut must allow for what Unicode case folding reaches (`ſ` is an `s`).
- Nothing may rescan the rest of a message once per element (`OpenElements`, the tokenizer's `unclosedRawText`). `HTMLPipelineFuzzTests` times the cases that did.

#### The output means one thing
Every check reads `HTMLTokenizer`'s tokens, so `serialize` must write something WebKit reads as those same tokens: `<` in text is escaped (removing a tag must not join text into a new one), attributes are escaped by Unicode scalar, only `<svg>`/`<math>` are written self-closed (HTML ignores `<style/>`'s slash), raw-text content can't close its own element, and `srcset` is rewritten from its parsed candidates. A new transformation must go through tokens, not edit the string. `ImageProxyTests` checks this against a real `WKWebView`.

#### When the proxy is unavailable
`ImageProxy` (`ThreadDetailModels.swift`) is `off` (the user's choice: images load directly), `ready`, or `unavailable` (on, but no key or no Worker URL). Unavailable never loads directly by itself:
- The rule list allows no remote images, and the renderer removes every remote reference from the message (`HTMLSanitizer.holdingBackRemoteImages`), including CSS ones. CSS fails closed: a declaration that could fetch and isn't plain (an escape, `var()`) is dropped. The same removal applies to any message whose images are not loaded.
- The message shows "Image proxy unavailable · Load directly". Tapping it loads that message's images from their senders until the user leaves the thread, and the line then reads "Images loaded directly". Only that web view gets a rule list allowing direct images (`WebViewPool.setLoadsImagesDirectly`); the thread's other messages stay held because their references are gone. "Load images" tapped while the proxy worked does not count.
- One-click unsubscribe opens the `mailto:` fallback, or says it can't, instead of posting to the sender.
- The off/ready/unavailable state is part of every render cache key, and an open thread rebuilds, after the matching rule list is installed, when it changes.

- **DKIM-Verified One-Click Unsubscribe (`DKIMUnsubscribeValidator.swift`):**
  - Trusts **only** the topmost Fastmail `Authentication-Results` header matching Fastmail's `authserv-id`.
  - Requires `dkim=pass`, matching `header.d` and `header.b`/`header.s`, and a matching `DKIM-Signature` that covers **both** `List-Unsubscribe` and `List-Unsubscribe-Post` (rejecting prefix collisions and cross-signature spoofing).
  - Only allows RFC 8058 one-click `POST` (via Worker `/unsub`) when verified; otherwise falls back safely to `mailto:`.
- **Images that fail to load:** WebKit never retries them, so `ThreadWebView` asks again after 1, 5 and 20 seconds. One CID provider serves each web view for its whole life, because replacing it cancels the images still loading.
- **Anti-Phishing Link Inspector (`LinkPhishingInspector` in `EmailHTMLHelpers.swift`):**
  - Compares visible anchor text against actual destination URL host before opening links in Safari, alerting the user on spoofed lookalike URLs.

---

## Opening a Thread

A tap must show the conversation on the next frame or two, so the main thread never reads or hashes a body to open one (`ThreadLoading.swift`):

- **`PreparedThreadCache`** holds the content and per-email digests (body hash, visible attachments) of threads the list preloaded or that were opened lately: at most 32 MB, least recently used first out. `ThreadDocumentRenderCache` holds their rendered documents (40, at most 16 MB). Both empty on a memory warning, sign-out and account switch, and after sign-out or a switch they take nothing more of that account, however late a load or render finishes.
- **`ThreadStamp`** is what tells whether loaded content is still current, without reading a body: each email's row id and the columns stored ahead of the bodies, its `email_body_versions` count for the bodies and everything behind them, and the mailboxes. Search indexing's bookkeeping and mailbox counts are left out. A new column of `emails` or `mailboxes` must be in the stamp or counted by the version's triggers; a test goes through the schema.
- **On tap**, a held thread is used at once if its stamp still matches the database.
- **Otherwise** the header (subject and senders from the list row) goes up at once, and `ThreadLoader`'s `ValueObservation` reads and hashes off the main thread. Documents are only ever rendered off the main thread.
- **The observation reads the stamp alone**, watching only the columns it has, so indexing mail doesn't wake it at all. When the stamp differs from that of what is shown, one read off the main thread takes content and stamp together; a newer stamp cancels it. Stamps arrive in commit order (`removeDuplicates`), but reads on a `DatabasePool` run beside each other, so nothing decides what is shown from inside the observation's fetch.
- **The view's body does no parsing and reads no Keychain.** `ThreadFacts` (labels, unsubscribe decisions, inline parts, delete plans) is made once per load, and `ThreadRenderSettingsCache` makes the settings again only when something observable they come from changes, or on returning to the app while the proxy is unavailable. A new input of `ThreadRenderSettings` belongs in the cache's `Inputs`, and the view takes the proxy's state from these settings, not from the Keychain again.
- **A finished render is compared** with the state now, by cache key. If they differ it goes up only when nothing else is on screen, and the current state is rendered next; until that is up, the page counts as outdated (`renderedDocumentIsOutdated`) and its build key alone doesn't make it the right one. Starting or finding a newer render cancels the older, and so does finding that the document on screen is the one wanted again: leaving the app switches the appearance back and forth for the system's snapshots. A render for another build key than the view now has (`wantedDocumentKey`) never goes up. The render's task can't work that out itself, as its copy of the view keeps the old environment values.
- **A failed read is retried** three times, then the ordinary empty state shows; returning to the app tries again.
- **Rendered documents hold no dates**, only the places for them (`DatedHTML`), which are filled in as the page is loaded. So a document cached or prepared on another day, or under another time zone or date format, is as good as new and the day is no part of the cache key. When dates change under a page on screen, `ThreadWebView` replaces just those texts (`updateDatesJS`, elements with `data-fm-date`), which leaves the scroll position, open messages and selection alone.
- **The header stays until the page is painted** (two animation frames), which is some frames after WebKit reports it loaded.

### Preparing What Is in View

`VisibleThreadPreloader` is told of the threads in view (and the next four) whenever the rows of the list change, which says nothing about which changed. It is also told when a setting that threads are rendered with changes (`ThreadRenderSettingsCache.Inputs`), and when the app becomes active:

- **It works in rounds.** One starts when the rows have been still for 200 ms, so a burst of changes or a fling makes for one round after it. A thread that has been in view for a second without being prepared doesn't wait for that. A round that can't read the database is tried again three times, then on the next change or on becoming active. Rounds never overlap and rows changing doesn't restart one; it skips threads that have left the view.
- **A round reads the stamps of all threads in view in one query** (`ThreadStamp.fetchAll`), without bodies. Only threads whose stamp isn't that of the held content are read in full. For the others the render key is worked out from the held content and its digests, and only those without a document for it are rendered. That is the key opening looks up, so a change of settings, appearance or downloaded attachments needs no rule of its own here. The settings come from a `ThreadRenderSettingsCache`, so a round reads no Keychain; an unavailable proxy is looked at again on becoming active or when a setting changes.
- **Opening relies on none of this.** It compares the stamp and looks up the key itself, so a round that hasn't happened yet costs time, never correctness.
- **What didn't fit in the caches isn't made again** while the thread stays in view unchanged; otherwise each round would push out what the last one made. A memory warning forgets this, and the next round prepares everything again.
- **Bodies** are asked for as rows appear (at most every 150 ms) without waiting for a round, except for threads known to have them all. Each round corrects that from the stamps, so a reply without its body is asked for then. When a download ends a round follows, which asks for nothing again.

### Missing Bodies

A message without its body must never pass for the whole message (`MessageBodyFetches.swift`):

- **`MessageBodyStatus`** is what each message shows: loading (skeleton), or its preview under a note saying that it is only a preview, and that the rest failed to load (with **Try Again**), will load once back online, is being tried again, or is no longer on the server. Only a message whose body is stored can say "(No message content)".
- **Try Again** asks for that message only. Bodies that failed are also asked for on opening the thread, reconnecting and returning to the app, and on nothing else: other changes to the thread don't ask again, and there is no polling. A download under way on reconnecting is repeated once if it fails. A message found to be gone is not asked for again, and going offline doesn't turn it into one that will load. Bodies that fail while collapsed say nothing until opened.
- **Outcomes belong to one visit** (`MessageBodyVisit`): leaving the thread or switching to another ends it, so that a late download has nothing to write to. A body that arrives by any route clears its outcome.
- **In-place updates wait for the page:** `ThreadWebViewController` holds every update (bodies, expansion, quoted text, recipients) until the web view has loaded the document it was made for, and drops those for an earlier document. `isLoading` turning false doesn't say which document finished (the previous one can, even after the next load was asked for), so the page is asked for its nonce (`<meta name="fm-document">`).
- **The note is part of `.fm-banners`**, outside the email's shadow root, and its link carries the document's action nonce, so an email can't imitate or trigger it. Updating a message in place keeps what is at the top of the screen where it was.
- **Caches:** `CacheKey.missingBodies` holds the status of every message without a body. `RenderedMessageBodyCache` takes only whole bodies, and `PreparedThreadCache` holds no statuses.
- **Compose** has one state, `ComposeViewModel.phase`: `loading`, `missing(reason)` or `ready`. Everything the message is filled in from is gathered first, and only from whole bodies, then applied in one step without waiting, ending in `ready`; an attempt that was overtaken is dropped whole. Only `ready` allows typing, attaching, sending, scheduling or saving, so a draft is never saved over with less, and the editor's page is hidden until its text is in it. Until then the sheet says what is missing (a new message shows its empty fields instead). A reply can go without the quote. A canceled scheduled message is likewise rebuilt as a draft only from its body.

## Sender Pictures (`App/Core/AvatarStore.swift`)

Uses the same sources as Fastmail's own client, in the same order. Mail in Spam, and senders whose name claims another address, only get initials.

1. **BIMI logo:** the mail server checks the sender's domain and puts the logo in the message as a base64 SVG `BIMI-Indicator` header. The result is kept per message, never per domain, as another message claiming the domain may not have passed. `SVGLogoRenderer` draws the SVG through an `<img>` in a web view with no JavaScript or network.
2. **Contact photo:** the `photo` entry in the ContactCard's `media`, downloaded as a JMAP blob.
3. **Gravatar:** looked up by the SHA-256 of the address through the image proxy, unless turned off in Settings. While the proxy is on but can't be used, it isn't asked at all.
4. **Website icon:** the icon of the website at the sender's domain, found by the Worker's `GET /icon`. The same setting turns it off. Fastmail uses its own logo service here, which is meant only for its own apps. This says nothing about whether the message is genuine.

Every picture is decoded and redrawn as a small PNG before it is shown or cached in `Caches/SenderPictures`. Lookups never delay a message: the page loads with initials and the picture is added afterwards.

---

## Native Read-Only Attachments & Recursive `.eml` (`App/Features/Attachments/` + `Packages/MIMEParser`)

- **PDF (`PDFAttachmentView.swift`):** Native `PDFKit` viewer with live in-document text search and match navigation.
- **Office Documents (`QuickLookAttachmentView.swift`):** Read-only `QLPreviewController` rendering for `.doc`, `.docx`, `.xls`, and `.xlsx` (cached locally in `AttachmentDiskCache` before presenting so QuickLook works offline).
- **Images (`ImageAttachmentView.swift`):** Zoomable viewer supporting raster images and animated GIFs.
- **Recursive `.eml` Viewer (`EMLPopupView.swift` + `Packages/MIMEParser`):**
  - Pure-Swift RFC 5322 / RFC 2047 / MIME multipart parser (`MIMEParser`, `HeaderParser`, `MultipartSplitter`, `ContentTransferDecoder`, `CharsetDecoder`, `AddressParser`, `RFC5322DateParser`, `SecurityHeaderParser`) with adversarial/fuzz tests.
  - Opens `.eml` attachments offline in a sheet with a unified `ScrollView` (so the subject/from/to header scrolls smoothly with the rendered message body) and supports opening nested `.eml` attachments recursively.

---

## Trailing-Only Quoted Reply Collapsing (`QuotedTextCollapser.swift`)

Implemented in `Packages/HTMLRendering/Sources/HTMLRendering/QuotedTextCollapser.swift` (with `QuoteDOM.swift`, `PlainTextQuotes.swift` and `QuotePatterns.swift`) and validated to **100/100** across a real 100-email Fastmail corpus (both HTML and plain text) plus 18 synthetic unit tests in `QuotedTextCollapserTests.swift`.

### Design: Option A (Trailing-Only Collapse) + Thread-Aware + Balanced DOM

Why **Option A (trailing-only)** instead of collapsing mid-message quotes?
- Collapsing quotes in the middle of an email destroys interleaved inline replies (`> Question 1` → `Answer 1` → `> Question 2` → `Answer 2`), making conversations unreadable.
- Option A guarantees we **only** collapse quoted history at the tail of a message where no new reply prose follows.

### Lightweight Balanced DOM Tree
- Built directly from `HTMLTokenizer.tokenize(_:)` (proper void elements, HTML5 implicit `<p>`/`<li>`/`<tr>`/`<td>` closing, exact tag/attribute serialization).
- **DoS / Stack-Overflow Protection:** `DOMBuilder.build` enforces `maxNestingDepth = 256` (iteratively breaking child links before returning `nil`), failing closed safely (`hasQuotedText = false`) on pathological input (tested with 50,000 nested `<div>` tags in ~44 ms).
- **Bounded work:**
  - Searching back or ahead over siblings and lines is repeated for every line that could start a quote, so all of it draws on one allowance per message (`WorkBudget`, 100,000 steps plus 4 per element or line; looking at one costs a step plus one per 64 bytes of its text). The stages run through `search`, the one place that heeds it: the stage that runs out counts for nothing, so what stands is the cut an earlier stage found, or none and the message is shown whole. Any new such loop must charge it, reading a subtree's lines included (`forEachLogicalLine`).
  - Non-leaf container `decodedText` is capped at 1,024 UTF-8 bytes during `computeMetrics` (leaf text nodes keep full text; no caller inspects > 800 bytes of a container).
  - Caches `indexInParent` (O(1)), `cachedContainerKind`, `hasBlockDescendant`, `hasBRDescendant`, and `blockDescendantCount` once in `computeMetrics`.
  - Precomputes anchor matches and O(N) suffix match counts once in Stage 1; caps prior-message anchor indexing (200 lines/message, 600 anchors total).
  - `Patterns.fromHeaderAnywhereRegex` and all regexes are hoisted as `private static let`.

### 4-Stage Pipeline & Precedence

1. **Forward Guard (outermost subject prefix `Fwd:` / `FW:` / localized):**
   - If `priorMessages.isEmpty` (**standalone forward**): returns `hasQuotedText = false` immediately.
   - If `!priorMessages.isEmpty` (**forward inside an existing thread**): skips Stages 2–4 and **only** allows Stage 1 if the forwarded body genuinely duplicates a prior message already visible in the same thread (never collapsing a freshly forwarded external email!).
2. **Pass A — Outermost Structural Cut (earliest in document order across Stage 2 & Stage 3):**
   - **Stage 2 (Balanced Client Containers):**
     - *Wrapper containers* (following siblings are OUTSIDE the quote — strict trailing-only check): `.gmail_quote`, `.gmail_extra`, `.gmail_quote_container`, `blockquote[type="cite"]`, `.AppleOriginalContents`, Fastmail `#qt`/`.qt` (with forward guard), `#mail-editor-reference-message-container`, `.yahoo_quoted*`, `.protonmail_quote`, `.spark-quote`, `.zmail_extra`, `.elided-text`, `.front-blockquote`.
     - *Divider-prefix markers* (the quoted body follows as subsequent siblings, often outside an enclosing wrapper `<div>`!): `#divRplyFwdMsg`, `#OLK_SRC_BODY_SECTION`, `.moz-cite-prefix`, and Outlook desktop `border-top` `<div>`/`<p>` elements verified to contain a mail header block (`From:` + `Sent:`/`Date:`/`To:`/`Subject:`).
   - **Stage 3 (Header Blocks & Tag-Stripped Attribution Lines):**
     - `From:` + `Sent:`/`Date:` (or 3+ mail header lines) across sibling blocks or `<br>`-separated runs.
     - `-----Original Message-----` (replies only).
     - Multilingual `On … wrote:` / `Am … schrieb …:` / `Le … a écrit :` / `El … escribió:` / `Il … ha scritto:` / `Op … schreef …:` / `Em … escreveu:` / `Den … skrev …:` / `W dniu … napisał:` evaluated on entity-decoded, tag-stripped text (so `<a href="mailto:">` inside the line never breaks matching) with a date/time/email cue requirement so normal prose never triggers.
   - Picking the **earliest valid document-order cut** across Stage 2 and Stage 3 ensures mixed-client threads (e.g. Samsung Mail `-------- Original message --------` replying to an email containing a nested `.gmail_quote`) always cut at the **outermost** boundary.
3. **Pass B — Stage 1 (Thread-Aware Content Matching):**
   - Indexes normalized non-signature body lines from earlier `PriorThreadMessage`s in the thread (stopping each prior message at its own first quote boundary so `isNearEnd` accurately protects that sender's signature, and tagging sign-offs, corporate disclaimers, unsubscribe footers, contact lines, and 1–2 word greetings/names as non-triggering).
   - Catches custom/unusual clients that insert no standard quote container or header.
   - Only overrides an earlier structural cut when it finds a **strong non-signature body match** strictly earlier in document order (so repeated same-sender corporate signatures/footers above the real quote divider never cut early!).
   - Enforces strict Option A on the flat path: rejects any cut if fresh unquoted reply prose follows the matched prior block (even inside the same parent `<div>`).
4. **Stage 4 — Reply-Only Trailing `<blockquote>` Fallback:**
   - Only runs when `isLikelyReply && !subjectIsForward`; collapses a strictly trailing `<blockquote>` (never standalone newsletter/GitHub PR `<blockquote>`s).
5. **Backward Expansion & Safety Valve:**
   - Walks backward across preceding siblings (and climbs out of empty wrapper `<div>`s) to absorb preceding `<hr>`, `#appendonsend`, `On … wrote:`, `From:/Sent:` headers, and horizontal divider lines, then trims trailing empty `<br>`/`<div>` spacers so there's no blank gap above the `•••` pill.
   - **Safety valve:** Rejects any cut that would leave zero meaningful visible text or non-tracking images before the cut point.

### Real-World Quirks Discovered & Fixed During the 100-Email Audit
1. **Fastmail `id="qt"` wraps BOTH replies AND forwards:** Blindly collapsing `#qt` broke 9/10 forwards; fixed with the standalone-forward + `Original message` forward guard.
2. **Repeated same-sender corporate signatures & unsubscribe footers:** Multi-line Outlook/Exclaimer signatures (8–15 lines) and unsubscribe footers matched earlier messages by the same sender above the real quote boundary; fixed by stopping prior-message indexing at its own first quote divider, tagging sign-offs/disclaimers/contact lines, and letting explicit structural boundaries beat weak Stage 1 matches.
3. **Outlook Word HTML & Samsung Mail wrapper `<div>`s around headers:** Both wrap `border-top` `From:/Sent:` or `-------- Original message --------` inside a `<div>` and place the quoted body as following siblings *outside* `</div>`; fixed by distinguishing `.dividerPrefix` document split points from `.wrapper` containers while still guarding against interleaved `<blockquote>` replies (`isFollowedByNonTrailingBlockquote`) and multi-column layout tables (`isInsideTableCellWithFollowingContent`).
4. **Exchange/OWA `id="appendonsend"` sits ABOVE the sender's signature:** Exchange injects the user's signature *after* `#appendonsend` and *before* `#divRplyFwdMsg`. `#appendonsend` must NEVER be classified as a quote divider—only tidied up as an ignorable marker if immediately adjacent to `#divRplyFwdMsg`.
5. **Fastmail HTML-to-text bare `**` and `<https://...>` lines inside `>` blocks:** Fastmail's generated `text/plain` omits `>` on wrapped markdown `**` and bare URL lines inside quoted blocks, which initially fooled the plain-text inline-reply guard; fixed in `hasNonQuotedPlainTextAfter`.
