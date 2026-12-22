import { describe, expect, it } from "vitest";
import { verifyAppAttestAttestation } from "../src/appAttest.js";
import type { Env } from "../src/types.js";
import {
  createAppAttestAttestationBase64,
  generateTestP256KeyPair,
  generateTestP384KeyPair,
} from "./helpers/mockDO.js";

const appId = "TEAMID1234.com.example.app";
const challenge = "server-challenge";

// Apple's real chain: a P-256 leaf signed ecdsa-with-SHA256 by a P-384 intermediate, which is
// signed ecdsa-with-SHA384 by a P-384 root.
async function verifyAppleShapedChain(options: { rogueRoot?: boolean; rogueIssuer?: boolean }) {
  const leaf = await generateTestP256KeyPair();
  const intermediate = await generateTestP384KeyPair();
  const root = await generateTestP384KeyPair();
  const other = await generateTestP384KeyPair();
  const attestationObjectBase64 = await createAppAttestAttestationBase64({
    leafKeyPair: leaf,
    rootCaPrivateKey: root.privateKey,
    intermediate: {
      privateKey: options.rogueIssuer ? other.privateKey : intermediate.privateKey,
      spkiBytes: intermediate.spkiBytes,
    },
    appId,
    challenge,
    environment: "development",
  });
  return verifyAppAttestAttestation({
    keyId: leaf.keyIdBase64,
    challenge,
    attestationObjectBase64,
    env: {
      DEV_MODE: "true",
      APP_ATTEST_APP_ID: appId,
      APP_ATTEST_ROOT_CA_SPKI_BASE64: options.rogueRoot ? other.spkiBase64 : root.spkiBase64,
    } as Env,
  });
}

describe("App Attest certificate chain with Apple's key types", () => {
  it("accepts a SHA-256 leaf issued by a P-384 intermediate", async () => {
    const result = await verifyAppleShapedChain({});
    expect(result.error).toBeUndefined();
    expect(result.ok).toBe(true);
  });

  it("rejects a leaf that the intermediate did not sign", async () => {
    const result = await verifyAppleShapedChain({ rogueIssuer: true });
    expect(result.ok).toBe(false);
    expect(result.error).toContain("depth 0");
  });

  it("rejects an intermediate that the trusted root did not sign", async () => {
    const result = await verifyAppleShapedChain({ rogueRoot: true });
    expect(result.ok).toBe(false);
    expect(result.error).toContain("depth 1");
  });
});
