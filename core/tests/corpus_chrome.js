// Screenshots pages in Chromium's built-in PDF viewer over the DevTools protocol.
// Reads JSON lines {"id","file","page","out"} on stdin, prints one JSON line each.
const { spawn } = require('child_process');
const fs = require('fs');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const profile = fs.mkdtempSync(require('os').tmpdir() + '/corpus-chrome-');
const waiting = new Map();
let ws, nextId = 0;

function send(method, params = {}, sessionId) {
  return new Promise((ok, bad) => {
    const id = ++nextId;
    const timer = setTimeout(() => bad(new Error(method + ' timed out')), 30000);
    waiting.set(id, (m) => { clearTimeout(timer); m.error ? bad(new Error(m.error.message)) : ok(m.result); });
    ws.send(JSON.stringify({ id, method, params, sessionId }));
  });
}

async function shoot({ id, file, page, out }) {
  const { targetId } = await send('Target.createTarget', { url: 'about:blank' });
  try {
    const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
    await send('Emulation.setDeviceMetricsOverride',
      { width: 1000, height: 1300, deviceScaleFactor: 1, mobile: false }, sessionId);
    const url = 'file://' + encodeURI(file) + '#page=' + (page + 1) + '&toolbar=0&navpanes=0&view=Fit';
    await send('Page.navigate', { url }, sessionId);
    // The viewer paints in stages: wait until the picture stops changing. A blank one is only a few kilobytes.
    let data = '', same = 0;
    for (let i = 0; i < 60 && !(same >= 3 && (data.length > 12000 || i > 30)); i++) {
      await sleep(400);
      const next = (await send('Page.captureScreenshot', { format: 'png' }, sessionId)).data;
      same = next === data ? same + 1 : 0;
      data = next;
    }
    fs.writeFileSync(out, Buffer.from(data, 'base64'));
    return { id, ok: true, bytes: data.length };
  } finally {
    await send('Target.closeTarget', { targetId }).catch(() => {});
  }
}

(async () => {
  const proc = spawn(process.argv[2], ['--headless=new', '--no-sandbox', '--disable-gpu', '--remote-debugging-port=0',
    '--user-data-dir=' + profile, '--no-first-run', '--hide-scrollbars', 'about:blank'], { stdio: 'ignore' });
  let port;
  for (let i = 0; i < 100 && !port; i++) {
    await sleep(100);
    try { port = fs.readFileSync(profile + '/DevToolsActivePort', 'utf8').split('\n'); } catch (e) {}
  }
  if (!port) throw new Error('Chromium did not start');
  ws = new WebSocket('ws://127.0.0.1:' + port[0] + port[1]);
  await new Promise((ok, bad) => { ws.onopen = ok; ws.onerror = bad; });
  ws.onmessage = (e) => { const m = JSON.parse(e.data); waiting.get(m.id)?.(m); };
  for await (const line of require('readline').createInterface({ input: process.stdin })) {
    const job = JSON.parse(line);
    const result = await shoot(job).catch((e) => ({ id: job.id, ok: false, error: String(e.message || e) }));
    process.stdout.write(JSON.stringify(result) + '\n');
  }
  ws.close();
  proc.kill();
  await sleep(500);
  fs.rmSync(profile, { recursive: true, force: true });
  process.exit(0);
})().catch((e) => { console.error(e); process.exit(1); });
