// 家庭药箱同步服务器（Node.js 单文件，无第三方依赖）
// 用法：FAMILY_CODES=你的家庭码 PORT=8787 node server.js
// 数据按家庭码的 SHA-256 哈希分文件落盘到 DATA_DIR（默认 ./data），服务器上不保存家庭码明文。
const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const PORT = parseInt(process.env.PORT || '8787', 10);
const HOST = process.env.HOST || '127.0.0.1'; // 默认只监听本机，靠 Nginx/Caddy 反代对外
const DATA_DIR = process.env.DATA_DIR || path.join(__dirname, 'data');
const ALLOW = (process.env.FAMILY_CODES || '').split(',').map(s => s.trim()).filter(Boolean);
const MAX_BODY = 40 * 1024 * 1024; // 照片 base64 内嵌，40MB 上限

fs.mkdirSync(DATA_DIR, { recursive: true });
if (!ALLOW.length) console.warn('[警告] 未设置 FAMILY_CODES：任何知道地址的人都能用自创家庭码建空间。正式部署请设置。');

function fileFor(code) {
  const h = crypto.createHash('sha256').update(code).digest('hex');
  return path.join(DATA_DIR, h + '.json');
}
function load(code) {
  try { return JSON.parse(fs.readFileSync(fileFor(code), 'utf8')); }
  catch { return { medicines: [], members: [], doseLogs: [] }; }
}
function save(code, data) {
  const f = fileFor(code), tmp = f + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(data));
  fs.renameSync(tmp, f);
}
// 按 id 合并，同 id 以 updatedAt 大者为准；deleted 墓碑记录保留，防止旧数据把删掉的顶回来
function mergeList(a, b) {
  const map = new Map();
  for (const r of [...(a || []), ...(b || [])]) {
    if (!r || !r.id) continue;
    const old = map.get(r.id);
    if (!old || (r.updatedAt || 0) >= (old.updatedAt || 0)) map.set(r.id, r);
  }
  return [...map.values()];
}
function mergeData(server, client) {
  return {
    medicines: mergeList(server.medicines, client.medicines),
    members: mergeList(server.members, client.members),
    doseLogs: mergeList(server.doseLogs, client.doseLogs),
  };
}
function send(res, code, obj) {
  const body = JSON.stringify(obj);
  res.writeHead(code, {
    'Content-Type': 'application/json; charset=utf-8',
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Headers': 'Content-Type, X-Family-Code',
    'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
  });
  res.end(body);
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://x');
  if (req.method === 'OPTIONS') return send(res, 204, {});
  if (url.pathname === '/api/health') return send(res, 200, { ok: true, service: 'family-medicine-box-sync', time: Date.now() });
  if (url.pathname !== '/api/sync' || req.method !== 'POST') return send(res, 404, { ok: false, error: 'not found' });

  let size = 0; const chunks = [];
  req.on('data', c => { size += c.length; if (size > MAX_BODY) { send(res, 413, { ok: false, error: '数据太大' }); req.destroy(); } else chunks.push(c); });
  req.on('end', () => {
    let body;
    try { body = JSON.parse(Buffer.concat(chunks).toString('utf8')); }
    catch { return send(res, 400, { ok: false, error: '请求格式错误' }); }
    const code = String(req.headers['x-family-code'] || body.familyCode || '').trim();
    if (code.length < 8) return send(res, 401, { ok: false, error: '家庭码至少 8 位' });
    if (ALLOW.length && !ALLOW.includes(code)) return send(res, 403, { ok: false, error: '家庭码不正确' });
    const merged = mergeData(load(code), body.data || {});
    save(code, merged);
    send(res, 200, { ok: true, data: merged, serverTime: Date.now() });
  });
});
server.listen(PORT, HOST, () => console.log(`家庭药箱同步服务已启动 http://${HOST}:${PORT} 数据目录 ${DATA_DIR}`));
