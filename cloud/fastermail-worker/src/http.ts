export function jsonResponse(
  body: unknown,
  status = 200,
  extraHeaders?: Record<string, string>,
): Response {
  const headers = new Headers({
    "content-type": "application/json",
    ...extraHeaders,
  });
  return new Response(JSON.stringify(body), { status, headers });
}

/**
 * Streams a request or response body up to `maxBytes` without buffering unbounded memory.
 * Rejects early if `Content-Length` already exceeds `maxBytes`.
 * Returns `null` if the payload exceeds `maxBytes`.
 */
export async function readBoundedBytes(
  request: Request | Response,
  maxBytes: number,
): Promise<Uint8Array | null> {
  const contentLength = request.headers.get("content-length");
  if (contentLength !== null) {
    const parsed = Number.parseInt(contentLength.trim(), 10);
    if (Number.isFinite(parsed) && parsed > maxBytes) {
      if (request.body) {
        await request.body.cancel().catch(() => {});
      }
      return null;
    }
  }

  if (!request.body) {
    return new Uint8Array(0);
  }

  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;

  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value) {
        total += value.byteLength;
        if (total > maxBytes) {
          await reader.cancel();
          return null;
        }
        chunks.push(value);
      }
    }
  } finally {
    reader.releaseLock();
  }

  const out = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    out.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return out;
}
