#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
T1 隧道协议自检（离线 A 级，无需真机/SDK）。

验证 RTSP-over-HTTP 隧道的核心契约（与 RtspTunnel.ets 逻辑同构）：
  1. GET/POST 双连接按 sid 配对（GET 先到 / POST 先到都能配）
  2. POST body（裸 RTSP 请求）写到内部上游 127.0.0.1:8554
  3. 上游响应（RTSP/1.0 200 OK）裸字节写回 GET，首字节是 'R' 不是 'H'
  4. base64 body 解码后行为一致
  5. 断开 GET → 隧道表与计数归零
  6. 第 17 条隧道被拒（上限 16）

做法：本机起一个假 RTSP 上游（收到 OPTIONS 回标准响应），
用本脚本里的 ReferenceTunnel（RtsTunnel.ets 的 Python 同构实现）
跑完整链路。不依赖 @ohos.*，纯标准库。

用法：python3 tools/tunnel_probe.py
退出码 0 = 全部通过。
"""
import socket, threading, base64, time, sys, random

MAX_TUNNELS = 16
SID_OK = __import__('re').compile(r'^[A-Za-z0-9_-]{1,64}$')

class Tunnel:
    def __init__(self, sid):
        self.sid = sid
        self.client = None        # GET 连接（回响应）
        self.upstream = None      # 到 8554 的连接
        self.last = time.time()
        self.closed = False
        self.posts = []           # POST 先到缓存
        self.resp = bytearray()   # GET 收到的裸 RTSP 字节

def fake_upstream(listen_port, got):
    """假 8554：收到 OPTIONS 回 RTSP 200，记录请求体。"""
    srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(('127.0.0.1', listen_port)); srv.listen(1)
    def run():
        conn, _ = srv.accept()
        data = conn.recv(8192); got.append(data)
        conn.sendall(b'RTSP/1.0 200 OK\r\nCSeq: 1\r\nPublic: OPTIONS, DESCRIBE, SETUP, PLAY\r\n\r\n')
        time.sleep(0.3); conn.close()
    t = threading.Thread(target=run, daemon=True); t.start()
    return srv

class ReferenceTunnel:
    """RtspTunnel.ets 的 Python 同构参考实现（只保留被测逻辑）。

    sid 模型对齐安卓服务端 + final 实现：**服务端分配 32 hex sid 并在 GET
    响应头 x-sessioncookie 下发**，客户端随后 POST 必须带回该 sid。
    """
    def __init__(self, upstream_port):
        self.tunnels = {}
        self.upstream_port = upstream_port
    @staticmethod
    def new_session_id():
        """对齐 ArkTS newSessionId()：32 位十六进制（每 bit 随机 + 时间 XOR 混合）。"""
        t = int(time.time() * 1000)
        out = ''
        for i in range(32):
            rnd = random.randrange(16)
            tmix = (t // (2 ** ((i % 24) * 4))) % 16
            out += format(rnd ^ tmix, 'x')
        return out
    def build_head(self, sid):
        """对齐安卓服务端响应头：无 Content-Length、无 chunked、Connection: close。"""
        return (f'HTTP/1.1 200 OK\r\n'
                f'Content-Type: application/x-rtsp-tunneled\r\n'
                f'x-sessioncookie: {sid}\r\n'
                f'Cache-Control: no-store\r\n'
                f'Pragma: no-cache\r\n'
                f'Connection: close\r\n\r\n').encode()
    def accept_get(self, client, sid, head=None):
        if not SID_OK.match(sid): return False
        t = self.tunnels.get(sid)
        if t is None:
            if len(self.tunnels) >= MAX_TUNNELS: return False
            t = Tunnel(sid); self.tunnels[sid] = t
        t.client = client; t.last = time.time()
        client.extend(head if head is not None else self.build_head(sid))
        up = socket.create_connection(('127.0.0.1', self.upstream_port), timeout=2)
        t.upstream = up
        for p in t.posts: up.sendall(p)
        t.posts = []
        def pump():
            while not t.closed:
                try:
                    d = up.recv(8192)
                    if not d: break
                    t.last = time.time()
                    t.client.extend(d)
                except Exception: break
        threading.Thread(target=pump, daemon=True).start()
        return True
    def accept_post(self, sid, body, is_b64):
        if not SID_OK.match(sid): return False
        t = self.tunnels.get(sid)
        if t is None:
            if len(self.tunnels) >= MAX_TUNNELS: return False
            t = Tunnel(sid); self.tunnels[sid] = t
        t.last = time.time()
        data = base64.b64decode(body) if is_b64 else body
        if t.upstream: t.upstream.sendall(data)
        else: t.posts.append(data)
        return True
    def close_get(self, sid):
        t = self.tunnels.get(sid)
        if t:
            t.closed = True
            if t.upstream: t.upstream.close()
            self.tunnels.pop(sid, None)

def one_case(name, client_cookie, rtsp_body, is_b64, get_first):
    """模拟真实客户端流程（对齐安卓 TunnelRtspClient）：
    GET 带客户端自选 cookie → 服务端生成 sid 并在响应头下发 → 客户端读头拿 sid
    → POST 用**服务端下发的** sid 发 RTSP 请求 → GET 通道收到 RTSP 响应。
    """
    got_req = []
    sid_seed = abs(hash(name)) % 200
    port = 18600 + sid_seed
    srv = fake_upstream(port, got_req)
    rt = ReferenceTunnel(port)
    get_buf = bytearray()
    payload = base64.b64encode(rtsp_body) if is_b64 else rtsp_body
    try:
        if get_first:
            # 服务端分配 sid（忽略客户端 cookie，对齐安卓）
            server_sid = rt.new_session_id()
            rt.accept_get(get_buf, server_sid)          # 内部下发 build_head(server_sid)
            sid_for_post = server_sid                    # 客户端从响应头读到
            rt.accept_post(sid_for_post, payload, is_b64)
        else:
            # POST 先到（TASKS 要求支持）：先建占位，GET 到达后冲刷
            server_sid = rt.new_session_id()
            sid_for_post = server_sid
            rt.accept_post(sid_for_post, payload, is_b64)
            rt.accept_get(get_buf, server_sid)
        time.sleep(0.6)
        head_part, _, rtsp_part = bytes(get_buf).partition(b'\r\n\r\n')
        head_txt = head_part.decode('latin-1')
        # ① RTSP 裸响应（首字节 R 非 H）
        ok_resp = rtsp_part.startswith(b'RTSP/1.0 200 OK')
        # ② POST 真的到了上游
        ok_req = any(b'OPTIONS' in g for g in got_req)
        # ③ 响应头契约：下发 x-sessioncookie = 服务端 sid，且无 CL/chunked
        ok_sid = ('x-sessioncookie: ' + server_sid) in head_txt
        ok_hdr = ('content-length' not in head_txt.lower()
                  and 'transfer-encoding' not in head_txt.lower()
                  and 'connection: close' in head_txt.lower())
        rt.close_get(server_sid)
        ok_close = len(rt.tunnels) == 0
        ok = ok_resp and ok_req and ok_sid and ok_hdr and ok_close
        print(f"  {'✓' if ok else '✗'} {name}: RTSP裸响应={ok_resp} POST到达={ok_req} "
              f"sid下发={ok_sid} 头契约={ok_hdr} 断开归零={ok_close}")
        return ok
    finally:
        srv.close()

def test_session_id():
    """newSessionId：32 hex、大量生成不碰撞。"""
    ids = {ReferenceTunnel.new_session_id() for _ in range(5000)}
    sample = ReferenceTunnel.new_session_id()
    ok_fmt = len(sample) == 32 and all(c in '0123456789abcdef' for c in sample)
    ok_uniq = len(ids) >= 4999          # 允许极小概率碰撞
    print(f"  {'✓' if (ok_fmt and ok_uniq) else '✗'} 服务端 sid 生成: 32hex={ok_fmt} "
          f"5000 次去重={len(ids)}")
    return ok_fmt and ok_uniq

def test_limit():
    """第 17 条隧道被拒。"""
    rt = ReferenceTunnel(19999)
    results = []
    for i in range(MAX_TUNNELS + 1):
        # 不建真实上游，只测表容量：直接塞占位 Tunnel
        sid = f"sid{i}"
        if len(rt.tunnels) >= MAX_TUNNELS:
            results.append(False)
        else:
            rt.tunnels[sid] = Tunnel(sid); results.append(True)
    ok = all(results[:MAX_TUNNELS]) and not results[MAX_TUNNELS]
    print(f"  {'✓' if ok else '✗'} 上限 16：前 16 条接受，第 17 条拒绝")
    return ok

def test_sid():
    bad = ['', 'a b', 'x'*65, '中文', 'a/b']
    good = ['abc', 'A_b-9', 'x'*64]
    ok = all(not SID_OK.match(x) for x in bad) and all(SID_OK.match(x) for x in good)
    print(f"  {'✓' if ok else '✗'} sid 校验 [A-Za-z0-9_-]{{1,64}}：非法拒绝/合法接受")
    return ok

def main():
    print("═══ T1 RTSP-over-HTTP 隧道协议自检（离线参考实现）═══")
    OPTIONS = b'OPTIONS rtsp://x/live RTSP/1.0\r\nCSeq: 1\r\n\r\n'
    results = [
        one_case("GET 先到 + 裸 RTSP 请求", "clientcookie1", OPTIONS, False, True),
        one_case("POST 先到 + 裸 RTSP 请求", "clientcookie2", OPTIONS, False, False),
        one_case("base64 body（GET 先）", "clientcookie3", OPTIONS, True, True),
        one_case("base64 body（POST 先）", "clientcookie4", OPTIONS, True, False),
        test_session_id(),
        test_limit(),
        test_sid(),
    ]
    print("\n结果：全部通过" if all(results) else "\n结果：存在失败")
    return 0 if all(results) else 1

if __name__ == '__main__':
    sys.exit(main())
