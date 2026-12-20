(function () {
  'use strict';

  var editorEl = document.getElementById('editor');
  var placeholderEl = document.getElementById('placeholder');
  var suppressChange = false;
  var canUndoState = false;
  var canRedoState = false;
  var changeTimer = null;

  var PURIFY_CONFIG = {
    RETURN_DOM_FRAGMENT: true,
    WHOLE_DOCUMENT: false,
    FORBID_TAGS: [
      'script', 'style', 'iframe', 'object', 'embed', 'applet',
      'form', 'input', 'button', 'textarea', 'select',
      'meta', 'link', 'base', 'noscript'
    ],
    FORBID_ATTR: ['srcdoc', 'class'],
    ADD_ATTR: ['data-fm-signature'],
    ALLOW_UNKNOWN_PROTOCOLS: false
  };

  var SAFE_QUOTE_STYLE_PROPS = {
    'color': true,
    'background-color': true,
    'font-weight': true,
    'font-style': true,
    'text-decoration': true,
    'text-align': true,
    'border': true,
    'border-left': true,
    'border-right': true,
    'border-top': true,
    'border-bottom': true,
    'border-collapse': true,
    'padding': true,
    'padding-left': true,
    'padding-right': true,
    'padding-top': true,
    'padding-bottom': true,
    'margin-left': true,
    'margin-right': true,
    'vertical-align': true,
    'width': true,
    'max-width': true
  };

  function isInsideQuoteOrSignature(node) {
    var cur = node;
    while (cur && cur.nodeType === Node.ELEMENT_NODE) {
      if (cur.tagName === 'BLOCKQUOTE' && (cur.getAttribute('id') === 'qt' || cur.getAttribute('type') === 'cite')) {
        return true;
      }
      if (cur.getAttribute && cur.getAttribute('data-fm-signature') === 'true') {
        return true;
      }
      cur = cur.parentNode;
    }
    return false;
  }

  function sanitizeInlineStyleValue(rawStyle) {
    if (!rawStyle) return '';
    var safeDecls = [];
    var parts = rawStyle.split(';');
    for (var i = 0; i < parts.length; i++) {
      var part = parts[i].trim();
      if (!part) continue;
      var colonIdx = part.indexOf(':');
      if (colonIdx <= 0) continue;
      var prop = part.slice(0, colonIdx).trim().toLowerCase();
      var val = part.slice(colonIdx + 1).trim();
      if (!SAFE_QUOTE_STYLE_PROPS[prop] || !val) continue;
      var lowerVal = val.toLowerCase();
      if (lowerVal.indexOf('url(') !== -1 ||
          lowerVal.indexOf('expression(') !== -1 ||
          lowerVal.indexOf('javascript:') !== -1 ||
          lowerVal.indexOf('behavior') !== -1 ||
          lowerVal.indexOf('-moz-binding') !== -1 ||
          lowerVal.indexOf('@import') !== -1 ||
          lowerVal.indexOf('!important') !== -1) {
        continue;
      }
      safeDecls.push(prop + ':' + val);
    }
    return safeDecls.join(';');
  }

  if (window.DOMPurify && typeof window.DOMPurify.addHook === 'function') {
    window.DOMPurify.addHook('uponSanitizeAttribute', function (node, data) {
      if (!data || !data.attrName) return;
      if (data.attrName.toLowerCase() === 'style') {
        if (!isInsideQuoteOrSignature(node)) {
          data.keepAttr = false;
          return;
        }
        var cleaned = sanitizeInlineStyleValue(data.attrValue || '');
        if (!cleaned) {
          data.keepAttr = false;
        } else {
          data.attrValue = cleaned;
        }
      }
    });
  }

  function postMessage(payload) {
    try {
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.squire) {
        window.webkit.messageHandlers.squire.postMessage(payload);
      }
    } catch (_) {}
  }

  function sanitizeToFragment(html) {
    if (window.DOMPurify && typeof window.DOMPurify.sanitize === 'function') {
      var frag = window.DOMPurify.sanitize(html || '', PURIFY_CONFIG);
      return document.importNode(frag, true);
    }
    // Fail closed to plain text if DOMPurify somehow failed to load.
    var fallback = document.createDocumentFragment();
    var div = document.createElement('div');
    div.textContent = html || '';
    fallback.appendChild(div);
    return fallback;
  }

  function extractPlainText(root) {
    var out = [];

    function endsWithNewline(arr) {
      if (!arr.length) return true;
      var last = arr[arr.length - 1];
      return last.length > 0 && last.charAt(last.length - 1) === '\n';
    }

    function walk(node) {
      if (!node) return;
      if (node.nodeType === Node.TEXT_NODE) {
        var text = (node.nodeValue || '').replace(/\u200B/g, '');
        out.push(text);
        return;
      }
      if (node.nodeType !== Node.ELEMENT_NODE) return;

      var tag = node.tagName;
      if (tag === 'BR') {
        out.push('\n');
        return;
      }
      if (tag === 'BLOCKQUOTE') {
        var inner = extractPlainText(node);
        var lines = inner.split('\n').map(function (line) {
          return line.length ? '> ' + line : '>';
        });
        if (out.length && !endsWithNewline(out)) out.push('\n');
        out.push(lines.join('\n'));
        out.push('\n');
        return;
      }
      if (tag === 'LI') {
        if (out.length && !endsWithNewline(out)) out.push('\n');
        var parentTag = node.parentElement ? node.parentElement.tagName : '';
        if (parentTag === 'OL') {
          var idx = 1;
          var sib = node.previousElementSibling;
          while (sib) {
            if (sib.tagName === 'LI') idx++;
            sib = sib.previousElementSibling;
          }
          out.push(idx + '. ');
        } else {
          out.push('- ');
        }
        for (var i = 0; i < node.childNodes.length; i++) {
          walk(node.childNodes[i]);
        }
        if (!endsWithNewline(out)) out.push('\n');
        return;
      }

      var isBlock = (tag === 'DIV' || tag === 'P' || tag === 'H1' || tag === 'H2' ||
                     tag === 'H3' || tag === 'H4' || tag === 'H5' || tag === 'H6' ||
                     tag === 'UL' || tag === 'OL' || tag === 'PRE' || tag === 'TR');

      if (isBlock && out.length && !endsWithNewline(out)) {
        out.push('\n');
      }
      for (var c = 0; c < node.childNodes.length; c++) {
        walk(node.childNodes[c]);
      }
      if (isBlock && !endsWithNewline(out)) {
        out.push('\n');
      }
    }

    for (var i = 0; i < root.childNodes.length; i++) {
      walk(root.childNodes[i]);
    }

    return out.join('')
      .replace(/\u00A0/g, ' ')
      .replace(/\n{3,}/g, '\n\n')
      .replace(/^\n+|\n+$/g, '');
  }

  function computeIsEmpty() {
    var text = (editorEl.textContent || '').replace(/[\u200B\u00A0\s]/g, '');
    if (text.length > 0) return false;
    if (editorEl.querySelector('img, blockquote, ul, ol, hr, table')) return false;
    return true;
  }

  function updatePlaceholder() {
    var empty = computeIsEmpty();
    if (empty) {
      placeholderEl.classList.add('visible');
    } else {
      placeholderEl.classList.remove('visible');
    }
    return empty;
  }

  var editor = new Squire(editorEl, {
    blockTag: 'DIV',
    blockAttributes: null,
    tagAttributes: {
      blockquote: { type: 'cite' }
    },
    addLinks: true,
    sanitizeToDOMFragment: function (html) {
      return sanitizeToFragment(html);
    }
  });

  function sendFormatState() {
    postMessage({
      type: 'formatState',
      bold: editor.hasFormat('B') || editor.hasFormat('STRONG'),
      italic: editor.hasFormat('I') || editor.hasFormat('EM'),
      underline: editor.hasFormat('U'),
      strikethrough: editor.hasFormat('S') || editor.hasFormat('STRIKE'),
      ul: editor.hasFormat('UL'),
      ol: editor.hasFormat('OL'),
      quote: editor.hasFormat('BLOCKQUOTE'),
      link: editor.hasFormat('A'),
      canUndo: canUndoState,
      canRedo: canRedoState
    });
  }

  function emitChangeNow() {
    var empty = updatePlaceholder();
    if (suppressChange) return;
    postMessage({
      type: 'change',
      html: editor.getHTML(),
      plainText: extractPlainText(editorEl),
      isEmpty: empty
    });
  }

  editor.addEventListener('input', function () {
    updatePlaceholder();
    if (suppressChange) return;
    if (changeTimer) clearTimeout(changeTimer);
    changeTimer = setTimeout(function () {
      changeTimer = null;
      emitChangeNow();
    }, 60);
  });

  editor.addEventListener('pathChange', function () {
    sendFormatState();
  });

  editor.addEventListener('select', function () {
    sendFormatState();
  });

  editor.addEventListener('undoStateChange', function (e) {
    canUndoState = !!(e && e.canUndo);
    canRedoState = !!(e && e.canRedo);
    sendFormatState();
  });

  editor.addEventListener('focus', function () {
    postMessage({ type: 'focus' });
    sendFormatState();
  });

  editor.addEventListener('blur', function () {
    if (changeTimer) {
      clearTimeout(changeTimer);
      changeTimer = null;
      emitChangeNow();
    }
    postMessage({ type: 'blur' });
  });

  window.FastermailEditor = {
    setTheme: function (theme) {
      var root = document.documentElement.style;
      if (theme.bg) root.setProperty('--fm-bg', theme.bg);
      if (theme.text) root.setProperty('--fm-text', theme.text);
      if (theme.placeholder) root.setProperty('--fm-placeholder', theme.placeholder);
      if (theme.accent) root.setProperty('--fm-accent', theme.accent);
      if (theme.quoteBorder) root.setProperty('--fm-quote-border', theme.quoteBorder);
      if (theme.quoteText) root.setProperty('--fm-quote-text', theme.quoteText);
    },

    setPlaceholder: function (text) {
      placeholderEl.textContent = text || '';
    },

    setHTML: function (html, moveCursorToStart) {
      suppressChange = true;
      try {
        editor.setHTML(html || '');
        if (moveCursorToStart) {
          editor.moveCursorToStart();
        }
        updatePlaceholder();
        sendFormatState();
      } finally {
        suppressChange = false;
      }
      return {
        html: editor.getHTML(),
        plainText: extractPlainText(editorEl),
        isEmpty: computeIsEmpty()
      };
    },

    replaceSignature: function (sigHTML) {
      var trimmed = (sigHTML || '').trim();
      var existing = editorEl.querySelector('[data-fm-signature="true"]');

      editor.modifyDocument(function () {
        if (!trimmed) {
          if (existing && existing.parentNode) {
            existing.parentNode.removeChild(existing);
          }
          return;
        }
        var frag = sanitizeToFragment(trimmed);
        var newSigEl = frag.querySelector ? frag.querySelector('[data-fm-signature="true"]') : null;
        if (!newSigEl) {
          newSigEl = document.createElement('div');
          newSigEl.setAttribute('data-fm-signature', 'true');
          newSigEl.appendChild(frag);
        }
        if (existing && existing.parentNode) {
          existing.parentNode.replaceChild(newSigEl, existing);
        } else {
          var quoteEl = editorEl.querySelector('blockquote#qt, blockquote[type="cite"]');
          var spacer = document.createElement('div');
          spacer.appendChild(document.createElement('br'));
          if (quoteEl && quoteEl.parentNode === editorEl) {
            // Insert before attribution line if immediately preceding quote, else before quote.
            var insertBeforeNode = quoteEl.previousElementSibling || quoteEl;
            editorEl.insertBefore(newSigEl, insertBeforeNode);
            editorEl.insertBefore(spacer, insertBeforeNode);
          } else {
            editorEl.appendChild(spacer);
            editorEl.appendChild(newSigEl);
          }
        }
      });

      sendFormatState();
      emitChangeNow();
      return {
        html: editor.getHTML(),
        plainText: extractPlainText(editorEl),
        isEmpty: computeIsEmpty()
      };
    },

    getSnapshot: function () {
      return {
        html: editor.getHTML(),
        plainText: extractPlainText(editorEl),
        isEmpty: computeIsEmpty()
      };
    },

    getSelectedText: function () {
      return editor.getSelectedText() || '';
    },

    exec: function (command, arg) {
      if (command === 'focus') {
        editor.focus();
        sendFormatState();
        return;
      }
      if (command === 'blur') {
        editor.blur();
        return;
      }

      editor.focus();
      switch (command) {
        case 'bold':
          if (editor.hasFormat('B') || editor.hasFormat('STRONG')) editor.removeBold();
          else editor.bold();
          break;
        case 'italic':
          if (editor.hasFormat('I') || editor.hasFormat('EM')) editor.removeItalic();
          else editor.italic();
          break;
        case 'underline':
          if (editor.hasFormat('U')) editor.removeUnderline();
          else editor.underline();
          break;
        case 'strikethrough':
          if (editor.hasFormat('S') || editor.hasFormat('STRIKE')) editor.removeStrikethrough();
          else editor.strikethrough();
          break;
        case 'ul':
          if (editor.hasFormat('UL')) editor.removeList();
          else editor.makeUnorderedList();
          break;
        case 'ol':
          if (editor.hasFormat('OL')) editor.removeList();
          else editor.makeOrderedList();
          break;
        case 'quote':
          if (editor.hasFormat('BLOCKQUOTE')) editor.decreaseQuoteLevel();
          else editor.increaseQuoteLevel();
          break;
        case 'link':
          if (arg && typeof arg === 'string' && arg.trim().length > 0) {
            editor.makeLink(arg.trim());
          } else {
            editor.removeLink();
          }
          break;
        case 'clearFormatting':
          editor.removeAllFormatting();
          break;
        case 'undo':
          editor.undo();
          break;
        case 'redo':
          editor.redo();
          break;
        default:
          return;
      }
      sendFormatState();
      emitChangeNow();
    }
  };

  updatePlaceholder();
  postMessage({ type: 'ready' });
})();
