import { FIXTURES_DIR, writeFixturesToDisk } from "./fixtures.ts";

const assets = writeFixturesToDisk(FIXTURES_DIR);
for (const asset of Object.values(assets)) {
  console.log(`Generated ${asset.name} (${asset.data.length} bytes, ${asset.mimeType})`);
}
