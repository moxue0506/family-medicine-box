#!/bin/bash
# 家庭药箱服务器更新：同步服务升级（新增千问视觉识别 engine=qwen，默认仍服务器 RapidOCR）
# 用法：sudo bash 家庭药箱服务器更新脚本.sh
# 千问密钥（可选）：把百炼 API-KEY 写入 /opt/medicine-box-sync/dashscope-key.txt，命令见脚本最后提示。
set -e
echo "== 备份旧版 server.js =="
mkdir -p /opt/medicine-box-sync
[ -f /opt/medicine-box-sync/server.js ] && cp /opt/medicine-box-sync/server.js /opt/medicine-box-sync/server.js.bak-$(date +%Y%m%d%H%M%S)
echo "== 写入新版 server.js =="
cat > /opt/medicine-box-sync/server.js <<'MEDBOX_EOF'
// 家庭药箱同步服务器（Node.js 单文件，无第三方依赖）
// 用法：FAMILY_CODES=你的家庭码 PORT=8787 node server.js
// 数据按家庭码的 SHA-256 哈希分文件落盘到 DATA_DIR（默认 ./data），服务器上不保存家庭码明文。
const http = require('http');
const https = require('https');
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

const CATS=['感冒发热','止痛','肠胃','外用','慢病','儿童','急救','老人慢特病常用药','其他'];
function qwenKey(){
  try{const k=fs.readFileSync('/opt/medicine-box-sync/dashscope-key.txt','utf8').trim();if(k)return k}catch{}
  return (process.env.DASHSCOPE_API_KEY||'').trim();
}
function recognizeQwen(image,res){
  const key=qwenKey();
  if(!key)return send(res,503,{ok:false,engine:'qwen',error:'服务器未配置千问密钥'});
  const model=process.env.QWEN_MODEL||'qwen-vl-plus';
  const img=image.startsWith('data:')?image:'data:image/jpeg;base64,'+image;
  const prompt='你是家庭药箱助手。看这张药品或处方照片，只返回一个 JSON 对象，不要解释、不要代码块。字段：{"name":"药名","spec":"规格如0.3g×20粒","usage":"用法用量如一次1粒，一日2次","expiry":"有效期YYYY-MM-DD，年月格式取月末","category":"从这些分类选一个：'+CATS.join('/')+'","quantity":"包装数量如20"}。看不清或没有的字段填空字符串。不要编造。';
  const payload=JSON.stringify({model,messages:[{role:'user',content:[{type:'image_url',image_url:{url:img}},{type:'text',text:prompt}]}],temperature:0.1});
  const endpoint=process.env.DASHSCOPE_BASE_URL||'https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions';
  let u;try{u=new URL(endpoint)}catch{return send(res,500,{ok:false,engine:'qwen',error:'千问接口地址配置错误'})}
  const lib=u.protocol==='http:'?http:https;
  const r=lib.request(u,{method:'POST',timeout:60000,headers:{'Content-Type':'application/json','Authorization':'Bearer '+key,'Content-Length':Buffer.byteLength(payload)}},resp=>{
    const cs=[];resp.on('data',c=>cs.push(c));
    resp.on('end',()=>{
      const raw=Buffer.concat(cs).toString('utf8');
      let j;try{j=JSON.parse(raw)}catch{return send(res,502,{ok:false,engine:'qwen',error:'千问接口返回异常（HTTP '+resp.statusCode+'）'})}
      if(resp.statusCode<200||resp.statusCode>=300){
        const msg=(j.error&&(j.error.message||j.error.code))||j.message||('HTTP '+resp.statusCode);
        return send(res,resp.statusCode,{ok:false,engine:'qwen',error:'千问识别失败：'+String(msg).slice(0,200)});
      }
      const text=String((((j.choices||[])[0]||{}).message||{}).content||'');
      let fields={};
      const m=text.match(/\{[\s\S]*\}/);
      if(m){try{fields=JSON.parse(m[0])}catch{}}
      const clean={};
      for(const k of ['name','spec','usage','expiry','category','quantity'])clean[k]=fields[k]==null?'':String(fields[k]).trim();
      if(clean.category&&!CATS.includes(clean.category))clean.category='';
      if(clean.expiry&&!/^\d{4}-\d{2}-\d{2}$/.test(clean.expiry))clean.expiry='';
      send(res,200,{ok:true,engine:'qwen',fields:clean,text});
    });
  });
  r.on('error',e=>send(res,502,{ok:false,engine:'qwen',error:'千问接口连接失败：'+e.message}));
  r.on('timeout',()=>{r.destroy();send(res,504,{ok:false,engine:'qwen',error:'千问识别超时'})});
  r.end(payload);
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
      const engine=String(body.engine||url.searchParams.get('engine')||'server').trim();
      if(engine==='qwen')return recognizeQwen(String(body.image),res);
      if(engine!=='server')return send(res,400,{ok:false,error:'未知识别引擎：'+engine});
      const payload = JSON.stringify({ image: body.image });
      const r = http.request(OCR_URL + '/recognize', { method: 'POST', timeout: 60000,
        headers: { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(payload) } }, resp => {
        const cs = []; resp.on('data', c => cs.push(c));
        resp.on('end', () => {
          try { const j=JSON.parse(Buffer.concat(cs).toString('utf8')); j.engine='server'; send(res, resp.statusCode, j); }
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
MEDBOX_EOF
chown -R medsync:medsync /opt/medicine-box-sync 2>/dev/null || true
echo "== 重启同步服务 =="
systemctl restart medicine-box-sync
sleep 2
echo "== 验证 =="
curl -s http://127.0.0.1:8787/api/health; echo
echo "完成。health 里 ocr:true 表示服务器识别正常。"
echo "如需千问识别，把百炼密钥写入（把 sk-xxx 换成你的密钥）："
echo "  echo 'sk-xxx' > /opt/medicine-box-sync/dashscope-key.txt && chmod 600 /opt/medicine-box-sync/dashscope-key.txt"
echo "写完不用重启，App 设置里选「千问视觉识别」即可。"
