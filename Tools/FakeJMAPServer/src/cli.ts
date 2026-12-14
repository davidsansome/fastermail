import { startFakeJMAPServer } from "./server.ts";

function parseArgs(argv: string[]): { host: string; port: number } {
  let host = "127.0.0.1";
  let port = 8080;

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--port" && i + 1 < argv.length) {
      port = Number(argv[++i]);
      if (!Number.isInteger(port) || port < 0 || port > 65535) {
        throw new Error(`Invalid --port value: ${argv[i]}`);
      }
    } else if (arg.startsWith("--port=")) {
      port = Number(arg.slice("--port=".length));
      if (!Number.isInteger(port) || port < 0 || port > 65535) {
        throw new Error(`Invalid --port value: ${arg}`);
      }
    } else if (arg === "--host" && i + 1 < argv.length) {
      host = argv[++i];
    } else if (arg.startsWith("--host=")) {
      host = arg.slice("--host=".length);
    }
  }

  return { host, port };
}

const { host, port } = parseArgs(process.argv.slice(2));
const handle = await startFakeJMAPServer({ host, port });

// Exact contract line for parallel swarm test runners to parse ephemeral port:
console.log(`LISTENING_URL=${handle.url}`);

const shutdown = async () => {
  await handle.close();
  process.exit(0);
};

process.on("SIGINT", () => void shutdown());
process.on("SIGTERM", () => void shutdown());
