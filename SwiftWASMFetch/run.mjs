// @ts-check
// Runs FetchDemo's WebAssembly under Node and has it fetch from the local Firewalk server.
// Build first: `./run` does both. Usage: node run.mjs [BASE_URL] (default http://localhost:8080).

import { instantiate } from "./.build/plugins/PackageToJS/outputs/Package/instantiate.js";
import { defaultNodeSetup } from "./.build/plugins/PackageToJS/outputs/Package/platforms/node.js";

const base = process.argv[2] ?? "http://localhost:8080";

await instantiate(await defaultNodeSetup());
/** @type {(url: string) => Promise<{ status: number, ok: boolean, contentType: string | null, body: string }>} */
const swiftFetch = /** @type {any} */ (globalThis).swiftFetch;

let failures = 0;
/** @param {boolean} condition @param {string} message */
function check(condition, message) {
    if (!condition) {
        failures++;
        console.error(`FAIL: ${message}`);
    }
}

// A JSON body, read as text.
const get = await swiftFetch(`${base}/get`);
console.log(`GET /get → ${get.status}, ${get.contentType}\n${get.body}`);
check(get.status === 200 && get.ok, `/get status ${get.status}`);
check(get.contentType?.startsWith("application/json") ?? false, `/get content type ${get.contentType}`);
check(JSON.parse(get.body).url === `${base}/get`, "/get echoes its URL");

// An error status resolves; it isn't an error.
const missing = await swiftFetch(`${base}/status/404`);
console.log(`GET /status/404 → ${missing.status}, ok: ${missing.ok}`);
check(missing.status === 404 && !missing.ok, `/status/404 status ${missing.status}`);

// A network failure rejects with FetchError's description.
try {
    await swiftFetch("http://127.0.0.1:1/");
    check(false, "fetch from a closed port resolved");
} catch (error) {
    console.log(`GET 127.0.0.1:1 → rejected: ${error.message}`);
}

if (failures > 0) {
    process.exit(1);
}
console.log("all checks passed");
