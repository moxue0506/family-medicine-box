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
