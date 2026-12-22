// Drive headless Chrome over CDP: open a page, wait for a condition, screenshot.
// Usage: node shot.mjs <url> <out.png> [waitExpr] [extraMs] [width] [height]
import { writeFileSync } from 'node:fs';

const [url, out, waitExpr = 'true', extraMs = '1500', width = '1280', height = '880'] = process.argv.slice(2);
const PORT = process.env.CDP_PORT ?? '9222';

async function targets() {
  const r = await fetch(`http://127.0.0.1:${PORT}/json/list`);
  return r.json();
}
async function newTab(u) {
  const r = await fetch(`http://127.0.0.1:${PORT}/json/new?${encodeURIComponent(u)}`, { method: 'PUT' });
  return r.json();
}

const tab = await newTab('about:blank');
const ws = new WebSocket(tab.webSocketDebuggerUrl);
let id = 0;
const pending = new Map();
const logs = [];
ws.onmessage = (e) => {
  const m = JSON.parse(e.data);
  if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); }
  if (m.method === 'Runtime.consoleAPICalled') logs.push('console: ' + m.params.args.map(a => a.value ?? a.description ?? a.type).join(' '));
  if (m.method === 'Runtime.exceptionThrown') logs.push('EXCEPTION: ' + (m.params.exceptionDetails.exception?.description ?? m.params.exceptionDetails.text));
  if (m.method === 'Log.entryAdded') logs.push('log: ' + m.params.entry.text);
};
await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
const send = (method, params = {}) => new Promise((res) => { const i = ++id; pending.set(i, res); ws.send(JSON.stringify({ id: i, method, params })); });

await send('Runtime.enable');
await send('Log.enable');
await send('Page.enable');
await send('Emulation.setDeviceMetricsOverride', { width: +width, height: +height, deviceScaleFactor: 2, mobile: false });
await send('Page.navigate', { url });

const deadline = Date.now() + 30000;
for (;;) {
  const r = await send('Runtime.evaluate', { expression: `(() => { try { return !!(${waitExpr}); } catch (e) { return false; } })()`, returnByValue: true });
  if (r.result?.result?.value === true) break;
  if (Date.now() > deadline) { console.error('TIMEOUT waiting for: ' + waitExpr); break; }
  await new Promise((r2) => setTimeout(r2, 100));
}
await new Promise((r) => setTimeout(r, +extraMs));

const h = await send('Runtime.evaluate', { expression: 'document.body.scrollHeight', returnByValue: true });
// Clip to the content, not to the layout viewport: the board is shorter than a
// window, and the slack printed as a band of empty page.
const full = Math.min(Math.max(360, h.result?.result?.value ?? +height), 2400);
await send('Emulation.setDeviceMetricsOverride', { width: +width, height: full, deviceScaleFactor: 2, mobile: false });
await new Promise((r) => setTimeout(r, 250));
const shot = await send('Page.captureScreenshot', { format: 'png' });
writeFileSync(out, Buffer.from(shot.result.data, 'base64'));
console.log('wrote', out, `${width}x${full}`);
for (const l of logs.slice(0, 20)) console.log('  ' + l);
await send('Page.close');
ws.close();
process.exit(0);
