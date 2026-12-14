import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { deflateSync } from "node:zlib";
import { buildZip, crc32 } from "./zip.ts";
import type { FixtureAsset } from "./types.ts";

const __dirname = dirname(fileURLToPath(import.meta.url));
export const FIXTURES_DIR = join(__dirname, "..", "fixtures");

function pngChunk(type: string, data: Buffer): Buffer {
  const typeBuf = Buffer.from(type, "ascii");
  const lenBuf = Buffer.alloc(4);
  lenBuf.writeUInt32BE(data.length, 0);
  const crcBuf = Buffer.alloc(4);
  crcBuf.writeUInt32BE(crc32(Buffer.concat([typeBuf, data])), 0);
  return Buffer.concat([lenBuf, typeBuf, data, crcBuf]);
}

/**
 * Generates a valid RGB PNG image using Node's built-in zlib.
 */
export function buildPng(
  width: number,
  height: number,
  pixelFn: (x: number, y: number) => [number, number, number],
): Buffer {
  const signature = Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]);

  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8; // bit depth
  ihdr[9] = 2; // color type: Truecolor RGB
  ihdr[10] = 0; // compression
  ihdr[11] = 0; // filter
  ihdr[12] = 0; // interlace

  const rowStride = 1 + width * 3;
  const raw = Buffer.alloc(rowStride * height);
  for (let y = 0; y < height; y++) {
    const rowStart = y * rowStride;
    raw[rowStart] = 0; // filter type 0 (None)
    for (let x = 0; x < width; x++) {
      const [r, g, b] = pixelFn(x, y);
      const px = rowStart + 1 + x * 3;
      raw[px] = r & 0xff;
      raw[px + 1] = g & 0xff;
      raw[px + 2] = b & 0xff;
    }
  }

  const compressed = deflateSync(raw, { level: 6 });

  return Buffer.concat([
    signature,
    pngChunk("IHDR", ihdr),
    pngChunk("IDAT", compressed),
    pngChunk("IEND", Buffer.alloc(0)),
  ]);
}

function pdfEscape(text: string): string {
  return text.replace(/\\/g, "\\\\").replace(/\(/g, "\\(").replace(/\)/g, "\\)");
}

/**
 * Generates a genuine, valid, searchable multi-page PDF 1.4 with exact xref offsets.
 */
export function buildPdf(pages: Array<{ title: string; lines: string[] }>): Buffer {
  const objects: string[] = [];
  // Object 1: Catalog
  objects.push("<< /Type /Catalog /Pages 2 0 R >>");

  const pageObjNums: number[] = [];
  const contentObjNums: number[] = [];
  // Object 2 will be Pages (placeholder), Object 3 will be Font
  objects.push(""); // placeholder for obj 2
  objects.push("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>");

  for (const page of pages) {
    const pageObjNum = objects.length + 1;
    const contentObjNum = objects.length + 2;
    pageObjNums.push(pageObjNum);
    contentObjNums.push(contentObjNum);

    const streamOps: string[] = [
      "BT",
      "/F1 18 Tf",
      "72 730 Td",
      `(${pdfEscape(page.title)}) Tj`,
      "/F1 12 Tf",
      "0 -28 Td",
    ];
    for (const line of page.lines) {
      streamOps.push(`(${pdfEscape(line)}) Tj`);
      streamOps.push("0 -18 Td");
    }
    streamOps.push("ET");
    const streamBody = streamOps.join("\n") + "\n";

    objects.push(
      `<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents ${contentObjNum} 0 R >>`,
    );
    objects.push(
      `<< /Length ${Buffer.byteLength(streamBody, "utf8")} >>\nstream\n${streamBody}endstream`,
    );
  }

  objects[1] = `<< /Type /Pages /Kids [${pageObjNums.map((n) => `${n} 0 R`).join(" ")}] /Count ${pageObjNums.length} >>`;

  const parts: Buffer[] = [Buffer.from("%PDF-1.4\n%\xE2\xE3\xCF\xD3\n", "binary")];
  const offsets: number[] = [0];
  let cursor = parts[0].length;

  for (let i = 0; i < objects.length; i++) {
    offsets.push(cursor);
    const objStr = `${i + 1} 0 obj\n${objects[i]}\nendobj\n`;
    const buf = Buffer.from(objStr, "utf8");
    parts.push(buf);
    cursor += buf.length;
  }

  const xrefOffset = cursor;
  const xrefLines = [`xref`, `0 ${objects.length + 1}`, `0000000000 65535 f `];
  for (let i = 1; i <= objects.length; i++) {
    xrefLines.push(`${String(offsets[i]).padStart(10, "0")} 00000 n `);
  }
  xrefLines.push(
    `trailer`,
    `<< /Size ${objects.length + 1} /Root 1 0 R >>`,
    `startxref`,
    `${xrefOffset}`,
    `%%EOF`,
    "",
  );
  parts.push(Buffer.from(xrefLines.join("\n"), "utf8"));
  return Buffer.concat(parts);
}

/**
 * Generates an RTF document saved with .doc extension (cleanly opened by QuickLook & Word).
 */
export function buildRtfDoc(title: string, paragraphs: string[]): Buffer {
  const rtfEscape = (s: string) =>
    s.replace(/\\/g, "\\\\").replace(/\{/g, "\\{").replace(/\}/g, "\\}");
  const body = paragraphs
    .map((p) => `\\pard\\sa180\\sl276\\slmult1\\f0\\fs24 ${rtfEscape(p)}\\par`)
    .join("\n");
  const rtf = [
    "{\\rtf1\\ansi\\ansicpg1252\\deff0",
    "{\\fonttbl{\\f0\\fswiss\\fcharset0 Helvetica;}}",
    "{\\info{\\title " + rtfEscape(title) + "}}",
    `\\pard\\sa240\\f0\\fs36\\b ${rtfEscape(title)}\\b0\\par`,
    body,
    "}",
  ].join("\n");
  return Buffer.from(rtf, "utf8");
}

function xmlEscape(s: string): string {
  return s
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

/**
 * Generates a genuine OOXML .docx archive (optionally with an external linked image for QuickLook leak tests).
 */
export function buildDocx(options: {
  title: string;
  paragraphs: string[];
  remoteImageUrl?: string;
}): Buffer {
  const { title, paragraphs, remoteImageUrl } = options;

  const contentTypes = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
  <Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
</Types>`;

  const rootRels = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
</Relationships>`;

  const remoteRel = remoteImageUrl
    ? `\n  <Relationship Id="rIdRemoteImg" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="${xmlEscape(remoteImageUrl)}" TargetMode="External"/>`
    : "";

  const docRels = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rIdStyles" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>${remoteRel}
</Relationships>`;

  const stylesXml = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
  <w:style w:type="paragraph" w:default="1" w:styleId="Normal">
    <w:name w:val="Normal"/>
    <w:rPr><w:sz w:val="22"/></w:rPr>
  </w:style>
  <w:style w:type="paragraph" w:styleId="Title">
    <w:name w:val="Title"/>
    <w:rPr><w:b/><w:sz w:val="36"/></w:rPr>
  </w:style>
</w:styles>`;

  const remoteDrawingXml = remoteImageUrl
    ? `
    <w:p>
      <w:r>
        <w:drawing>
          <wp:inline distT="0" distB="0" distL="0" distR="0"
            xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing">
            <wp:extent cx="914400" cy="914400"/>
            <wp:docPr id="1" name="External Tracker Image"/>
            <a:graphic xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
              <a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture">
                <pic:pic xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture">
                  <pic:nvPicPr>
                    <pic:cNvPr id="1" name="External Tracker Image"/>
                    <pic:cNvPicPr/>
                  </pic:nvPicPr>
                  <pic:blipFill>
                    <a:blip r:link="rIdRemoteImg" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"/>
                    <a:stretch><a:fillRect/></a:stretch>
                  </pic:blipFill>
                  <pic:spPr>
                    <a:xfrm><a:off x="0" y="0"/><a:ext cx="914400" cy="914400"/></a:xfrm>
                    <a:prstGeom prst="rect"><a:avLst/></a:prstGeom>
                  </pic:spPr>
                </pic:pic>
              </a:graphicData>
            </a:graphic>
          </wp:inline>
        </w:drawing>
      </w:r>
    </w:p>`
    : "";

  const paragraphXml = paragraphs
    .map(
      (p) =>
        `    <w:p><w:r><w:t xml:space="preserve">${xmlEscape(p)}</w:t></w:r></w:p>`,
    )
    .join("\n");

  const documentXml = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"
            xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <w:body>
    <w:p><w:pPr><w:pStyle w:val="Title"/></w:pPr><w:r><w:t>${xmlEscape(title)}</w:t></w:r></w:p>
${paragraphXml}${remoteDrawingXml}
    <w:sectPr><w:pgSz w:w="12240" w:h="15840"/></w:sectPr>
  </w:body>
</w:document>`;

  return buildZip([
    { name: "[Content_Types].xml", content: contentTypes },
    { name: "_rels/.rels", content: rootRels },
    { name: "word/document.xml", content: documentXml },
    { name: "word/_rels/document.xml.rels", content: docRels },
    { name: "word/styles.xml", content: stylesXml },
  ]);
}

/**
 * Generates a multi-sheet SpreadsheetML .xls file readable by QuickLook & Excel.
 */
export function buildSpreadsheetMlXls(
  sheets: Array<{ name: string; rows: Array<Array<string | number>> }>,
): Buffer {
  const worksheetsXml = sheets
    .map((sheet) => {
      const rowsXml = sheet.rows
        .map((row) => {
          const cellsXml = row
            .map((cell) => {
              if (typeof cell === "number") {
                return `        <Cell><Data ss:Type="Number">${cell}</Data></Cell>`;
              }
              return `        <Cell><Data ss:Type="String">${xmlEscape(cell)}</Data></Cell>`;
            })
            .join("\n");
          return `      <Row>\n${cellsXml}\n      </Row>`;
        })
        .join("\n");
      return `  <Worksheet ss:Name="${xmlEscape(sheet.name)}">\n    <Table>\n${rowsXml}\n    </Table>\n  </Worksheet>`;
    })
    .join("\n");

  const xml = `<?xml version="1.0" encoding="UTF-8"?>
<?mso-application progid="Excel.Sheet"?>
<Workbook xmlns="urn:schemas-microsoft-com:office:spreadsheet"
          xmlns:o="urn:schemas-microsoft-com:office:office"
          xmlns:x="urn:schemas-microsoft-com:office:excel"
          xmlns:ss="urn:schemas-microsoft-com:office:spreadsheet">
${worksheetsXml}
</Workbook>
`;
  return Buffer.from(xml, "utf8");
}

function colLetter(index: number): string {
  let n = index + 1;
  let result = "";
  while (n > 0) {
    const rem = (n - 1) % 26;
    result = String.fromCharCode(65 + rem) + result;
    n = Math.floor((n - 1) / 26);
  }
  return result;
}

/**
 * Generates a genuine multi-sheet OOXML .xlsx archive.
 */
export function buildXlsx(
  sheets: Array<{ name: string; rows: Array<Array<string | number>> }>,
): Buffer {
  const sharedStrings: string[] = [];
  const sharedStringMap = new Map<string, number>();

  const internString = (s: string): number => {
    const existing = sharedStringMap.get(s);
    if (existing !== undefined) return existing;
    const idx = sharedStrings.length;
    sharedStrings.push(s);
    sharedStringMap.set(s, idx);
    return idx;
  };

  const sheetFiles: Array<{ name: string; content: string }> = [];
  const sheetOverrides: string[] = [];
  const workbookSheets: string[] = [];
  const workbookRels: string[] = [];

  sheets.forEach((sheet, idx) => {
    const sheetNum = idx + 1;
    sheetOverrides.push(
      `  <Override PartName="/xl/worksheets/sheet${sheetNum}.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>`,
    );
    workbookSheets.push(
      `    <sheet name="${xmlEscape(sheet.name)}" sheetId="${sheetNum}" r:id="rIdSheet${sheetNum}"/>`,
    );
    workbookRels.push(
      `  <Relationship Id="rIdSheet${sheetNum}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet${sheetNum}.xml"/>`,
    );

    const rowsXml = sheet.rows
      .map((row, rIdx) => {
        const rowNum = rIdx + 1;
        const cellsXml = row
          .map((cell, cIdx) => {
            const ref = `${colLetter(cIdx)}${rowNum}`;
            if (typeof cell === "number") {
              return `<c r="${ref}"><v>${cell}</v></c>`;
            }
            const ssIdx = internString(cell);
            return `<c r="${ref}" t="s"><v>${ssIdx}</v></c>`;
          })
          .join("");
        return `    <row r="${rowNum}">${cellsXml}</row>`;
      })
      .join("\n");

    sheetFiles.push({
      name: `xl/worksheets/sheet${sheetNum}.xml`,
      content: `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <sheetData>
${rowsXml}
  </sheetData>
</worksheet>`,
    });
  });

  const contentTypes = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
  <Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>
  <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
${sheetOverrides.join("\n")}
</Types>`;

  const rootRels = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
</Relationships>`;

  const workbookXml = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
${workbookSheets.join("\n")}
  </sheets>
</workbook>`;

  const wbRelsXml = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
${workbookRels.join("\n")}
  <Relationship Id="rIdSharedStrings" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>
  <Relationship Id="rIdStyles" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
</Relationships>`;

  const sharedStringsXml = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="${sharedStrings.length}" uniqueCount="${sharedStrings.length}">
${sharedStrings.map((s) => `  <si><t>${xmlEscape(s)}</t></si>`).join("\n")}
</sst>`;

  const stylesXml = `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts>
  <fills count="1"><fill><patternFill patternType="none"/></fill></fills>
  <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
  <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
  <cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs>
</styleSheet>`;

  return buildZip([
    { name: "[Content_Types].xml", content: contentTypes },
    { name: "_rels/.rels", content: rootRels },
    { name: "xl/workbook.xml", content: workbookXml },
    { name: "xl/_rels/workbook.xml.rels", content: wbRelsXml },
    { name: "xl/sharedStrings.xml", content: sharedStringsXml },
    { name: "xl/styles.xml", content: stylesXml },
    ...sheetFiles,
  ]);
}

function wrapBase64(buf: Buffer): string {
  const b64 = buf.toString("base64");
  const lines: string[] = [];
  for (let i = 0; i < b64.length; i += 76) {
    lines.push(b64.slice(i, i + 76));
  }
  return lines.join("\r\n");
}

/**
 * Generates a standalone .eml and a nested .eml (containing an inner .eml with its own PDF + inline cid: image).
 */
export function buildFixtureAssets(): Record<string, FixtureAsset> {
  const samplePhotoPng = buildPng(64, 48, (x, y) => [
    Math.min(255, 30 + x * 3),
    Math.min(255, 90 + y * 3),
    210,
  ]);

  const inlineLogoPng = buildPng(48, 48, (x, y) => {
    const dx = x - 24;
    const dy = y - 24;
    const inside = dx * dx + dy * dy <= 18 * 18;
    return inside ? [20, 120, 214] : [245, 247, 250];
  });

  const safeBannerPng = buildPng(120, 40, (x, y) => [
    18,
    Math.min(255, 110 + x),
    Math.min(255, 160 + y * 2),
  ]);

  const pixelPng = buildPng(1, 1, () => [255, 255, 255]);

  const sampleReportPdf = buildPdf([
    {
      title: "Fastermail Q4 Engineering Report",
      lines: [
        "Executive Summary: Offline-first JMAP sync architecture.",
        "Target framerate: 120fps scrolling with GRDB SQLite WAL + FTS5.",
        "Key milestone: Zero-knowledge Cloudflare push and image proxy.",
        "Searchable token: FASTERMAIL-PDF-PAGE1-VERIFIED",
      ],
    },
    {
      title: "Page 2: Latency & Reliability Benchmarks",
      lines: [
        "Cold launch to interactive inbox: under 150ms.",
        "FTS5 search over 100k messages: under 15ms p95.",
        "Outbox idempotency verified under commit-then-drop faults.",
        "Searchable token: FASTERMAIL-PDF-PAGE2-VERIFIED",
      ],
    },
  ]);

  const embeddedReceiptPdf = buildPdf([
    {
      title: "Acme Cloud Invoice #INV-2026-0412",
      lines: [
        "Billed to: David Sansome <david@fastermail.test>",
        "Amount Paid: $42.00 USD",
        "Status: Paid in full via corporate card.",
        "Searchable token: NESTED-EML-EMBEDDED-PDF",
      ],
    },
  ]);

  const sampleMemoDoc = buildRtfDoc("Fastermail Architecture Memo", [
    "This legacy .doc fixture uses valid RTF formatting so QuickLook and Word open it cleanly offline.",
    "All attachments are cached locally with LRU eviction and open-file pinning.",
    "Searchable token: FASTERMAIL-DOC-MEMO",
  ]);

  const sampleSpecDocx = buildDocx({
    title: "Fastermail JMAP Sync Specification",
    paragraphs: [
      "1. Session Discovery: Fetch /.well-known/jmap and store capabilities and rate limits.",
      "2. Delta Sync: Use Email/changes and Thread/changes with state tokens persisted in SQLite.",
      "3. Undo Send: Encode FUTURERELEASE HOLDFOR parameters on EmailSubmission envelope.",
    ],
  });

  const remoteImageLeakDocx = buildDocx({
    title: "Quarterly Partner Brief (Remote Image Leak Test)",
    paragraphs: [
      "This DOCX intentionally contains an external linked image relationship pointing to tracker.example.test.",
      "QuickLook must never leak network requests when previewing untrusted Office documents.",
    ],
    remoteImageUrl: "https://tracker.example.test/docx-leak.png",
  });

  const sampleBudgetXls = buildSpreadsheetMlXls([
    {
      name: "Summary",
      rows: [
        ["Category", "Planned USD", "Actual USD"],
        ["Infrastructure", 1200, 1140],
        ["Testing Devices", 2400, 2350],
        ["Total", 3600, 3490],
      ],
    },
    {
      name: "Q1 Expenses",
      rows: [
        ["Date", "Vendor", "Amount"],
        ["2026-01-10", "Cloudflare", 25],
        ["2026-02-01", "Fastmail", 60],
        ["2026-03-15", "Apple Developer", 99],
      ],
    },
  ]);

  const sampleFinancialsXlsx = buildXlsx([
    {
      name: "Overview",
      rows: [
        ["Metric", "Q1", "Q2"],
        ["Active Accounts", 120, 340],
        ["Sync Latency ms", 85, 62],
        ["Crash-Free %", 99.95, 99.99],
      ],
    },
    {
      name: "Line Items",
      rows: [
        ["Item", "Department", "Cost"],
        ["Worker Compute", "Cloud", 45],
        ["CI Runners", "Infra", 180],
        ["Security Audit", "Security", 1500],
      ],
    },
  ]);

  const forwardedEml = [
    "From: Alice Chen <alice@fastermail.test>",
    "To: David Sansome <david@fastermail.test>",
    "Date: Thu, 12 Mar 2026 09:30:00 +0000",
    "Subject: Forwarded: Design Review Notes",
    "Message-ID: <forwarded-001@fastermail.test>",
    "MIME-Version: 1.0",
    'Content-Type: multipart/alternative; boundary="fwd-alt-boundary"',
    "",
    "--fwd-alt-boundary",
    'Content-Type: text/plain; charset="utf-8"',
    "",
    "Hi David,",
    "",
    "Attached are the design review notes from yesterday's meeting.",
    "Let's ship the crisp typography updates this week.",
    "",
    "--fwd-alt-boundary",
    'Content-Type: text/html; charset="utf-8"',
    "",
    "<html><body><p>Hi David,</p><p>Attached are the <strong>design review notes</strong> from yesterday's meeting.</p></body></html>",
    "--fwd-alt-boundary--",
    "",
  ].join("\r\n");

  const innerReceiptEml = [
    "From: Acme Billing <billing@acme.test>",
    "To: David Sansome <david@fastermail.test>",
    "Date: Wed, 11 Mar 2026 14:22:00 +0000",
    "Subject: =?UTF-8?B?UmVjZWlwdDogQWNtZSBDbG91ZCAjSU5WLTIwMjYtMDQxMg==?=",
    "Message-ID: <inner-receipt-001@acme.test>",
    "MIME-Version: 1.0",
    'Content-Type: multipart/mixed; boundary="inner-mixed-boundary"',
    "",
    "--inner-mixed-boundary",
    'Content-Type: multipart/related; boundary="inner-rel-boundary"',
    "",
    "--inner-rel-boundary",
    'Content-Type: text/html; charset="utf-8"',
    "",
    '<html><body><h2>Acme Cloud Receipt</h2><p><img src="cid:receipt-badge@fastermail.test" alt="Badge" width="48" height="48"/></p><p>Your invoice PDF is attached inside this nested message.</p></body></html>',
    "--inner-rel-boundary",
    'Content-Type: image/png; name="receipt-badge.png"',
    "Content-Transfer-Encoding: base64",
    "Content-ID: <receipt-badge@fastermail.test>",
    'Content-Disposition: inline; filename="receipt-badge.png"',
    "",
    wrapBase64(inlineLogoPng),
    "--inner-rel-boundary--",
    "--inner-mixed-boundary",
    'Content-Type: application/pdf; name="embedded-receipt.pdf"',
    "Content-Transfer-Encoding: base64",
    'Content-Disposition: attachment; filename="embedded-receipt.pdf"',
    "",
    wrapBase64(embeddedReceiptPdf),
    "--inner-mixed-boundary--",
    "",
  ].join("\r\n");

  const nestedOuterEml = [
    "From: Bob Rivera <bob@fastermail.test>",
    "To: David Sansome <david@fastermail.test>",
    "Date: Thu, 12 Mar 2026 16:05:00 +0000",
    "Subject: Fwd: Quarterly Receipt (Nested EML)",
    "Message-ID: <nested-outer-001@fastermail.test>",
    "MIME-Version: 1.0",
    'Content-Type: multipart/mixed; boundary="outer-mixed-boundary"',
    "",
    "--outer-mixed-boundary",
    'Content-Type: text/plain; charset="utf-8"',
    "",
    "Forwarding the original Acme billing email as an RFC 822 attachment.",
    "Open the nested .eml to inspect its inline cid: image and embedded PDF invoice.",
    "",
    "--outer-mixed-boundary",
    'Content-Type: message/rfc822; name="inner-receipt.eml"',
    'Content-Disposition: attachment; filename="inner-receipt.eml"',
    "",
    innerReceiptEml,
    "--outer-mixed-boundary--",
    "",
  ].join("\r\n");

  return {
    "sample-report.pdf": {
      name: "sample-report.pdf",
      mimeType: "application/pdf",
      data: sampleReportPdf,
    },
    "embedded-receipt.pdf": {
      name: "embedded-receipt.pdf",
      mimeType: "application/pdf",
      data: embeddedReceiptPdf,
    },
    "sample-memo.doc": {
      name: "sample-memo.doc",
      mimeType: "application/msword",
      data: sampleMemoDoc,
    },
    "sample-spec.docx": {
      name: "sample-spec.docx",
      mimeType:
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
      data: sampleSpecDocx,
    },
    "remote-image-leak.docx": {
      name: "remote-image-leak.docx",
      mimeType:
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
      data: remoteImageLeakDocx,
    },
    "sample-budget.xls": {
      name: "sample-budget.xls",
      mimeType: "application/vnd.ms-excel",
      data: sampleBudgetXls,
    },
    "sample-financials.xlsx": {
      name: "sample-financials.xlsx",
      mimeType:
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
      data: sampleFinancialsXlsx,
    },
    "sample-photo.png": {
      name: "sample-photo.png",
      mimeType: "image/png",
      data: samplePhotoPng,
    },
    "inline-logo.png": {
      name: "inline-logo.png",
      mimeType: "image/png",
      data: inlineLogoPng,
    },
    "safe-banner.png": {
      name: "safe-banner.png",
      mimeType: "image/png",
      data: safeBannerPng,
    },
    "pixel.png": {
      name: "pixel.png",
      mimeType: "image/png",
      data: pixelPng,
    },
    "forwarded-message.eml": {
      name: "forwarded-message.eml",
      mimeType: "message/rfc822",
      data: Buffer.from(forwardedEml, "utf8"),
    },
    "nested-outer.eml": {
      name: "nested-outer.eml",
      mimeType: "message/rfc822",
      data: Buffer.from(nestedOuterEml, "utf8"),
    },
  };
}

export function writeFixturesToDisk(dir: string = FIXTURES_DIR): Record<string, FixtureAsset> {
  mkdirSync(dir, { recursive: true });
  const assets = buildFixtureAssets();
  for (const asset of Object.values(assets)) {
    writeFileSync(join(dir, asset.name), asset.data);
  }
  return assets;
}

export function loadOrGenerateFixtures(dir: string = FIXTURES_DIR): Record<string, FixtureAsset> {
  const generated = buildFixtureAssets();
  const result: Record<string, FixtureAsset> = {};
  for (const [key, asset] of Object.entries(generated)) {
    const filePath = join(dir, asset.name);
    if (existsSync(filePath)) {
      result[key] = {
        name: asset.name,
        mimeType: asset.mimeType,
        data: readFileSync(filePath),
      };
    } else {
      result[key] = asset;
    }
  }
  return result;
}
