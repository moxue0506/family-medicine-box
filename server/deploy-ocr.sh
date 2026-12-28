#!/bin/bash
# 家庭药箱服务器 OCR 部署（RapidOCR）：在 Ubuntu 服务器上以 root 运行，幂等可重复执行
# 用法：bash deploy-ocr.sh
set -e
echo "== 1/6 检查 Python 环境 =="
if ! python3 -m venv --help >/dev/null 2>&1; then
  apt-get update && apt-get install -y python3 python3-venv python3-pip
fi
echo "== 2/6 安装 RapidOCR（中文检测/识别/方向分类模型随包自带，约几百 MB）=="
mkdir -p /opt/medicine-box-ocr
[ -d /opt/medicine-box-ocr/venv ] || python3 -m venv /opt/medicine-box-ocr/venv
/opt/medicine-box-ocr/venv/bin/pip install -q --upgrade pip
/opt/medicine-box-ocr/venv/bin/pip install -q rapidocr-onnxruntime
echo "== 3/6 写入 OCR 服务程序 =="
cat > /opt/medicine-box-ocr/ocr_server.py <<'PYEOF'
#!/usr/bin/env python3
# 家庭药箱服务器 OCR 服务（RapidOCR，中文检测/识别/方向分类，支持竖排文字）
# 只监听本机 127.0.0.1:8788，由同步服务 /api/recognize 转发，不直接对外。
# POST /recognize  {"image": "<base64 或 data URL>"}  ->  {"ok":true,"text":"...","lines":[...]}
# GET  /health     ->  {"ok":true,"service":"family-medicine-box-ocr"}
import base64
import io
import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = os.environ.get("OCR_HOST", "127.0.0.1")
PORT = int(os.environ.get("OCR_PORT", "8788"))
MAX_BODY = 20 * 1024 * 1024

print("正在加载 RapidOCR 模型…", flush=True)
from rapidocr_onnxruntime import RapidOCR

engine = RapidOCR()
print("RapidOCR 模型加载完成", flush=True)


def recognize(image_bytes):
    result, _ = engine(image_bytes)
    lines = []
    if result:
        # result 每项: [box(4点), text, score]；按阅读顺序粗排：先上后下、再左后右
        def sort_key(item):
            box = item[0]
            ys = [p[1] for p in box]
            xs = [p[0] for p in box]
            return (min(ys) // 20, min(xs))
        for item in sorted(result, key=sort_key):
            text = (item[1] or "").strip()
            if text:
                lines.append(text)
    return lines


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _send(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            self._send(200, {"ok": True, "service": "family-medicine-box-ocr"})
        else:
            self._send(404, {"ok": False, "error": "not found"})

    def do_POST(self):
        if self.path != "/recognize":
            return self._send(404, {"ok": False, "error": "not found"})
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0 or length > MAX_BODY:
            return self._send(413, {"ok": False, "error": "图片太大或为空"})
        try:
            body = json.loads(self.rfile.read(length).decode("utf-8"))
            image = str(body.get("image") or "")
            if "," in image and image.startswith("data:"):
                image = image.split(",", 1)[1]
            image_bytes = base64.b64decode(image)
            if not image_bytes:
                raise ValueError("empty image")
        except Exception:
            return self._send(400, {"ok": False, "error": "图片格式错误"})
        try:
            lines = recognize(image_bytes)
        except Exception as e:
            return self._send(500, {"ok": False, "error": "识别失败：" + str(e)[:200]})
        self._send(200, {"ok": True, "text": "\n".join(lines), "lines": lines})


if __name__ == "__main__":
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    print(f"OCR 服务已启动 http://{HOST}:{PORT}", flush=True)
    server.serve_forever()
PYEOF
id medsync >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin medsync
chown -R medsync:medsync /opt/medicine-box-ocr
cat > /etc/systemd/system/medicine-box-ocr.service <<'EOF'
[Unit]
Description=Family Medicine Box OCR (RapidOCR)
After=network.target
[Service]
User=medsync
WorkingDirectory=/opt/medicine-box-ocr
Environment=OCR_HOST=127.0.0.1
Environment=OCR_PORT=8788
ExecStart=/opt/medicine-box-ocr/venv/bin/python /opt/medicine-box-ocr/ocr_server.py
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF
echo "== 4/6 更新同步服务（新增 /api/recognize 转发）=="
mkdir -p /opt/medicine-box-sync
[ -f /opt/medicine-box-sync/server.js ] && cp /opt/medicine-box-sync/server.js /opt/medicine-box-sync/server.js.bak
cat > /opt/medicine-box-sync/server.js <<'JSEOF'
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
const OCR_URL = process.env.OCR_URL || 'http://127.0.0.1:8788'; // 本机 RapidOCR 服务（deploy-ocr.sh 部署）
let ocrOk = false, ocrCheckedAt = 0;
function checkOcr() {
  if (Date.now() - ocrCheckedAt < 30000) return;
  ocrCheckedAt = Date.now();
  const r = http.get(OCR_URL + '/health', { timeout: 2000 }, resp => { ocrOk = resp.statusCode === 200; resp.resume(); });
  r.on('error', () => { ocrOk = false; });
  r.on('timeout', () => { ocrOk = false; r.destroy(); });
}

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
  if (url.pathname === '/api/health') { checkOcr(); return send(res, 200, { ok: true, service: 'family-medicine-box-sync', ocr: ocrOk, time: Date.now() }); }
  if ((url.pathname !== '/api/sync' && url.pathname !== '/api/recognize') || req.method !== 'POST') return send(res, 404, { ok: false, error: 'not found' });

  let size = 0; const chunks = [];
  req.on('data', c => { size += c.length; if (size > MAX_BODY) { send(res, 413, { ok: false, error: '数据太大' }); req.destroy(); } else chunks.push(c); });
  req.on('end', () => {
    let body;
    try { body = JSON.parse(Buffer.concat(chunks).toString('utf8')); }
    catch { return send(res, 400, { ok: false, error: '请求格式错误' }); }
    const code = String(req.headers['x-family-code'] || body.familyCode || '').trim();
    if (code.length < 8) return send(res, 401, { ok: false, error: '家庭码至少 8 位' });
    if (ALLOW.length && !ALLOW.includes(code)) return send(res, 403, { ok: false, error: '家庭码不正确' });
    if (url.pathname === '/api/recognize') {
      if (!body.image) return send(res, 400, { ok: false, error: '缺少图片' });
      const payload = JSON.stringify({ image: body.image });
      const r = http.request(OCR_URL + '/recognize', { method: 'POST', timeout: 60000,
        headers: { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(payload) } }, resp => {
        const cs = []; resp.on('data', c => cs.push(c));
        resp.on('end', () => {
          try { send(res, resp.statusCode, JSON.parse(Buffer.concat(cs).toString('utf8'))); }
          catch { send(res, 502, { ok: false, error: 'OCR 服务返回异常' }); }
        });
      });
      r.on('error', () => send(res, 503, { ok: false, error: '服务器识别服务未启动（请在服务器上运行 deploy-ocr.sh）' }));
      r.on('timeout', () => { r.destroy(); send(res, 504, { ok: false, error: '服务器识别超时' }); });
      r.end(payload);
      return;
    }
    const merged = mergeData(load(code), body.data || {});
    save(code, merged);
    send(res, 200, { ok: true, data: merged, serverTime: Date.now() });
  });
});
server.listen(PORT, HOST, () => console.log(`家庭药箱同步服务已启动 http://${HOST}:${PORT} 数据目录 ${DATA_DIR}`));
JSEOF
chown -R medsync:medsync /opt/medicine-box-sync
echo "== 5/6 启动 OCR 与同步服务 =="
systemctl daemon-reload
systemctl enable medicine-box-ocr
systemctl restart medicine-box-ocr
systemctl restart medicine-box-sync
echo "等待 OCR 模型加载（首次约 10-30 秒）…"
for i in $(seq 1 30); do
  if curl -s http://127.0.0.1:8788/health | grep -q '"ok": *true'; then break; fi
  sleep 2
done
echo "== 6/6 验证 =="
echo -n "OCR 服务: "; curl -s http://127.0.0.1:8788/health; echo
sleep 1
echo -n "同步服务: "; curl -s http://127.0.0.1:8787/api/health; echo
echo "部署完成。App 升到 v1.4 后拍照即走服务器识别；health 里 ocr:true 表示识别服务正常。"
