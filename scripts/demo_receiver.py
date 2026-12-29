#!/usr/bin/env python3
"""本机示例服务：接收自动化发来的消息，并用固定答案回答提问。只用标准库。

用法：
    RECEIVE_KEY=<接收消息服务的密钥> ANSWER_KEY=<提供回答服务的密钥> python3 scripts/demo_receiver.py

在 App 的「设置 → 连接 → 自己的服务」里添加：
    接收消息  http://127.0.0.1:8787/events
    提供回答  http://127.0.0.1:8787/ask
"""
import hashlib
import hmac
import json
import os
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

KEYS = {"/events": os.environ.get("RECEIVE_KEY", ""), "/ask": os.environ.get("ANSWER_KEY", "")}
seen = set()  # 真实服务应当持久化


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        key = KEYS.get(self.path)
        if not key:
            return self.reply(404)
        stamp, delivery = self.headers.get("X-Timestamp", ""), self.headers.get("Idempotency-Key", "")
        signed = f"{stamp}\n{delivery}\n".encode() + body
        expected = "sha256=" + hmac.new(key.encode(), signed, hashlib.sha256).hexdigest()
        if not hmac.compare_digest(expected, self.headers.get("X-Signature", "")):
            return self.reply(401)
        if not stamp.isdigit() or abs(time.time() - int(stamp)) > 300:
            return self.reply(401)

        event = json.loads(body)
        if self.path == "/ask":
            print("提问：", event["message"]["question"], flush=True)
            return self.reply(200, {"event_id": event["event_id"], "reply": {"text": "（示例答案）今天由小林值班。"}})
        if delivery not in seen:  # 重复投递也返回成功，但只处理一次
            seen.add(delivery)
            print("消息：", json.dumps(event, ensure_ascii=False), flush=True)
        self.reply(200)

    def reply(self, status, data=None):
        payload = json.dumps(data, ensure_ascii=False).encode() if data else b""
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    print("正在监听 http://127.0.0.1:8787", flush=True)
    HTTPServer(("127.0.0.1", 8787), Handler).serve_forever()
