import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, it } from "node:test";
import { FIXTURES_DIR } from "../src/fixtures.ts";
import { startFakeJMAPServer } from "../src/server.ts";
import { JMAP_CORE_CAPABILITY, JMAP_MAIL_CAPABILITY } from "../src/types.ts";

describe("Deterministic binary fixtures & seeded dataset completeness", () => {
  it("validates every real binary fixture on disk (PDF, DOC, DOCX, remote-leak DOCX, XLS, XLSX, PNG, nested EML)", () => {
    const expectedFiles = [
      "sample-report.pdf",
      "embedded-receipt.pdf",
      "sample-memo.doc",
      "sample-spec.docx",
      "remote-image-leak.docx",
      "sample-budget.xls",
      "sample-financials.xlsx",
      "sample-photo.png",
      "inline-logo.png",
      "safe-banner.png",
      "pixel.png",
      "forwarded-message.eml",
      "nested-outer.eml",
    ];

    for (const file of expectedFiles) {
      const p = join(FIXTURES_DIR, file);
      assert.ok(existsSync(p), `Missing fixture file: ${file}`);
      assert.ok(readFileSync(p).length > 0, `Empty fixture file: ${file}`);
    }

    // Multi-page searchable PDF
    const pdfStr = readFileSync(join(FIXTURES_DIR, "sample-report.pdf"), "latin1");
    assert.ok(pdfStr.startsWith("%PDF-1.4"));
    assert.ok(pdfStr.includes("/Count 2"));
    assert.ok(pdfStr.includes("FASTERMAIL-PDF-PAGE1-VERIFIED"));
    assert.ok(pdfStr.includes("FASTERMAIL-PDF-PAGE2-VERIFIED"));
    assert.ok(pdfStr.includes("xref") && pdfStr.includes("%%EOF"));

    // Legacy .doc (RTF)
    const docStr = readFileSync(join(FIXTURES_DIR, "sample-memo.doc"), "utf8");
    assert.ok(docStr.startsWith("{\\rtf1\\ansi"));
    assert.ok(docStr.includes("FASTERMAIL-DOC-MEMO"));

    // OOXML .docx (spec & remote-image leak) verified via unzip
    const specDocxPath = join(FIXTURES_DIR, "sample-spec.docx");
    const specList = execFileSync("unzip", ["-l", specDocxPath], { encoding: "utf8" });
    assert.ok(specList.includes("word/document.xml"));
    execFileSync("unzip", ["-t", specDocxPath]);

    const leakDocxPath = join(FIXTURES_DIR, "remote-image-leak.docx");
    execFileSync("unzip", ["-t", leakDocxPath]);
    const leakRels = execFileSync("unzip", ["-p", leakDocxPath, "word/_rels/document.xml.rels"], {
      encoding: "utf8",
    });
    assert.ok(leakRels.includes('TargetMode="External"'));
    assert.ok(leakRels.includes("https://tracker.example.test/docx-leak.png"));

    // Multi-sheet .xls (SpreadsheetML)
    const xlsStr = readFileSync(join(FIXTURES_DIR, "sample-budget.xls"), "utf8");
    assert.ok(xlsStr.includes('<?mso-application progid="Excel.Sheet"?>'));
    assert.equal((xlsStr.match(/<Worksheet /g) ?? []).length, 2);

    // Multi-sheet .xlsx (OOXML ZIP)
    const xlsxPath = join(FIXTURES_DIR, "sample-financials.xlsx");
    execFileSync("unzip", ["-t", xlsxPath]);
    const xlsxList = execFileSync("unzip", ["-l", xlsxPath], { encoding: "utf8" });
    assert.ok(xlsxList.includes("xl/worksheets/sheet1.xml"));
    assert.ok(xlsxList.includes("xl/worksheets/sheet2.xml"));

    // Valid PNG magic + IHDR + IDAT + IEND
    for (const pngFile of ["sample-photo.png", "inline-logo.png", "safe-banner.png", "pixel.png"]) {
      const buf = readFileSync(join(FIXTURES_DIR, pngFile));
      assert.deepEqual(
        [...buf.subarray(0, 8)],
        [137, 80, 78, 71, 13, 10, 26, 10],
        `Bad PNG signature for ${pngFile}`,
      );
      assert.ok(buf.includes(Buffer.from("IHDR")));
      assert.ok(buf.includes(Buffer.from("IDAT")));
      assert.ok(buf.includes(Buffer.from("IEND")));
    }

    // Nested .eml containing inner .eml with inline cid: PNG + embedded searchable PDF
    const nestedEml = readFileSync(join(FIXTURES_DIR, "nested-outer.eml"), "utf8");
    assert.ok(nestedEml.includes('Content-Type: message/rfc822; name="inner-receipt.eml"'));
    assert.ok(nestedEml.includes('src="cid:receipt-badge@fastermail.test"'));
    assert.ok(nestedEml.includes('filename="embedded-receipt.pdf"'));

    // Extract and decode the base64 PDF inside nested-outer.eml
    const pdfMatch =
      /filename="embedded-receipt\.pdf"\r\n\r\n([A-Za-z0-9+/=\r\n]+?)\r\n--inner-mixed-boundary--/.exec(
        nestedEml,
      );
    assert.ok(pdfMatch, "Expected base64 PDF payload inside nested-outer.eml");
    const decodedPdf = Buffer.from(pdfMatch[1].replace(/\r?\n/g, ""), "base64").toString("latin1");
    assert.ok(decodedPdf.startsWith("%PDF-1.4"));
    assert.ok(decodedPdf.includes("NESTED-EML-EMBEDDED-PDF"));
  });

  it("seeds all required mailboxes, threads, and email test scenarios in default account", async () => {
    const srv = await startFakeJMAPServer({ port: 0 });
    try {
      const resp = await fetch(`${srv.url}/jmap`, {
        method: "POST",
        headers: {
          Authorization: "Bearer fake-dev-token",
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          using: [JMAP_CORE_CAPABILITY, JMAP_MAIL_CAPABILITY],
          methodCalls: [
            ["Mailbox/get", { accountId: "acc-1" }, "m"],
            ["Email/get", { accountId: "acc-1", fetchAllBodyValues: true }, "e"],
          ],
        }),
      });
      const json = (await resp.json()) as {
        methodResponses: Array<[string, { list: Array<Record<string, unknown>> }, string]>;
      };
      const mailboxes = json.methodResponses[0][1].list;
      const emails = json.methodResponses[1][1].list;

      const mbById = new Map(mailboxes.map((m) => [String(m.id), m]));
      for (const id of [
        "mb-inbox",
        "mb-archive",
        "mb-trash",
        "mb-junk",
        "mb-drafts",
        "mb-sent",
        "mb-scheduled",
        "mb-work",
        "mb-finance",
        "mb-finance-receipts",
        "mb-travel",
        "mb-newsletters",
      ]) {
        assert.ok(mbById.has(id), `Missing seeded mailbox ${id}`);
      }
      assert.equal(mbById.get("mb-finance-receipts")?.parentId, "mb-finance");

      const emailById = new Map(emails.map((e) => [String(e.id), e]));
      // Dark-mode CSS email
      const darkBv = emailById.get("em-darkmode")?.bodyValues as Record<string, { value: string }>;
      assert.ok(
        Object.values(darkBv).some((b) => b.value.includes("prefers-color-scheme: dark")),
      );
      // Tracker-heavy email with known tracker domains + safe local image
      const trackerBv = emailById.get("em-trackers")?.bodyValues as Record<string, { value: string }>;
      const trackerHtml = Object.values(trackerBv)
        .map((b) => b.value)
        .join("\n");
      assert.ok(trackerHtml.includes("sendgrid.net"));
      assert.ok(trackerHtml.includes("mailchimpapp.com"));
      assert.ok(trackerHtml.includes("display:none"));
      assert.ok(trackerHtml.includes(`${srv.url}/static/safe-banner.png`));

      // Inline cid: email
      const inlineAtts = emailById.get("em-inline-cid")?.attachments as Array<{
        cid: string | null;
        disposition: string | null;
      }>;
      assert.ok(inlineAtts.some((a) => a.cid === "logo@fastermail.test" && a.disposition === "inline"));

      // > 90 days old email
      const oldMs = Date.parse(String(emailById.get("em-old-inbox")?.receivedAt));
      const newestMs = Date.parse(String(emailById.get("em-proj-3")?.receivedAt));
      assert.ok((newestMs - oldMs) / 86400_000 > 90);
    } finally {
      await srv.close();
    }
  });
});
