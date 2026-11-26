# -*- coding: utf-8 -*-
"""真机 RTSP-over-HTTP 隧道探针：GET 建隧道读 sid，POST 发 RTSP 报文，GET 侧收响应。"""
import socket, sys, time, re

HOST = sys.argv[1] if len(sys.argv) > 1 else '192.168.43.94:8080'
COOKIE = 'camtoken=' + (open(sys.argv[2], encoding='utf-8').read().strip() if len(sys.argv) > 2 else 'x')
host, port = HOST.split(':')
port = int(port)

def http_get(path, cookie):
    s = socket.create_connection((host, port), timeout=5)
    s.sendall((f'GET {path} HTTP/1.1\r\nHost: {host}:{port}\r\nCookie: {cookie}\r\n\r\n').encode())
    return s

def http_post(path, body, cookie, sid):
    s = socket.create_connection((host, port), timeout=5)
    data = body.encode() if isinstance(body, str) else body
    s.sendall((f'POST {path} HTTP/1.1\r\nHost: {host}:{port}\r\nCookie: {cookie}\r\n'
               f'X-SessionCookie: {sid}\r\nContent-Type: application/octet-stream\r\n'
               f'Content-Length: {len(data)}\r\n\r\n').encode() + data)
    return s

# 1. GET 建隧道
get_sock = http_get('/rtsp', COOKIE)
get_sock.settimeout(5)
buf = b''
while b'\r\n\r\n' not in buf:
    b1 = get_sock.recv(4096)
    if not b1: break
    buf += b1
head = buf.split(b'\r\n\r\n')[0].decode('utf-8', 'replace')
print('--- GET 响应头 ---')
print(head)
m = re.search(r'x-sessioncookie:\s*([0-9a-f]{32})', head, re.I)
if not m:
    print('FAIL: 未拿到服务端 sid'); sys.exit(1)
sid = m.group(1)
print('sid =', sid, 'OK')
# 头部之后的字节是流式数据开头
stream = buf.split(b'\r\n\r\n', 1)[1]

# 2. POST 发 RTSP OPTIONS
post_sock = http_post('/rtsp', 'OPTIONS rtsp://x/live RTSP/1.0\r\nCSeq: 1\r\n\r\n', COOKIE, sid)
time.sleep(1.5)
post_sock.close()

# 3. GET 侧读 RTSP 响应
get_sock.settimeout(3)
deadline = time.time() + 4
got = stream
try:
    while time.time() < deadline and b'RTSP/1.0 200' not in got:
        b1 = get_sock.recv(4096)
        if not b1: break
        got += b1
except socket.timeout:
    pass
print('--- GET 侧收到 ---')
print(got[:200])
ok = b'RTSP/1.0 200' in got and b'Public' in got
print('隧道往返: ' + ('PASS' if ok else 'FAIL'))

# 4. 断开 GET，稍后验证 rtspTunnelClients 归零
get_sock.close()
time.sleep(2)
try:
    import urllib.request
    req = urllib.request.Request(f'http://{host}:{port}/api/state')
    req.add_header('Cookie', COOKIE)
    st = json.loads(urllib.request.urlopen(req, timeout=5).read())
    print('断开后 rtspTunnelClients =', st.get('rtspTunnelClients'))
except Exception as e:
    print('state 查询失败', e)
