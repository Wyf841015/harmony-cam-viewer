"""本地播放验证代理：把带鉴权的设备流转成无鉴权的同源地址，供 headless 浏览器测试。

用法: python tools/proxy_play.py <device_ip> <password> [port]
页面: http://127.0.0.1:8899/player
"""
import http.server
import socket
import sys
import threading
import urllib.request

DEVICE = sys.argv[1] if len(sys.argv) > 1 else '192.168.43.94'
PWD = sys.argv[2] if len(sys.argv) > 2 else '123456'
PORT = int(sys.argv[3]) if len(sys.argv) > 3 else 8899
BASE = 'http://%s:8080' % DEVICE

COOKIE = ''


def login():
    global COOKIE
    req = urllib.request.Request(BASE + '/api/login?pwd=' + PWD, method='POST')
    with urllib.request.urlopen(req, timeout=8) as r:
        sc = r.headers.get('Set-Cookie') or ''
    COOKIE = sc.split(';')[0]
    print('[login]', sc)


PAGE = b"""<!DOCTYPE html><html><head><meta charset="utf-8"><title>probe</title></head>
<body><video id="v" muted autoplay playsinline width="640"></video>
<pre id="out">running</pre>
<script>
const v = document.getElementById('v');
const out = document.getElementById('out');
const log = (m) => { out.textContent += '\\n' + m; };
v.addEventListener('error', () => {
  log('ERROR code=' + (v.error && v.error.code) + ' msg=' + (v.error && v.error.message));
});
v.addEventListener('loadedmetadata', () => {
  log('METADATA w=' + v.videoWidth + ' h=' + v.videoHeight + ' dur=' + v.duration);
});
v.addEventListener('playing', () => { log('PLAYING'); });
v.src = '/s.mp4';
setTimeout(() => {
  log('RESULT t=' + v.currentTime.toFixed(2) + ' w=' + v.videoWidth +
      ' h=' + v.videoHeight + ' ready=' + v.readyState + ' paused=' + v.paused +
      ' err=' + (v.error ? v.error.code : 0));
  log('DONE');
}, 7000);
</script></body></html>"""


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *a):
        pass

    def do_GET(self):
        if self.path.startswith('/mse'):
            import os
            here = os.path.dirname(os.path.abspath(__file__))
            body = open(os.path.join(here, 'mse_probe.html'), 'rb').read()
            self.send_response(200)
            self.send_header('Content-Type', 'text/html; charset=utf-8')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path.startswith('/player'):
            self.send_response(200)
            self.send_header('Content-Type', 'text/html; charset=utf-8')
            self.send_header('Content-Length', str(len(PAGE)))
            self.end_headers()
            self.wfile.write(PAGE)
            return
        if self.path.startswith('/s.mp4'):
            req = urllib.request.Request(BASE + '/stream.mp4', headers={'Cookie': COOKIE})
            try:
                up = urllib.request.urlopen(req, timeout=20)
            except Exception as e:
                self.send_response(502)
                self.send_header('Content-Length', '0')
                self.end_headers()
                print('[proxy] upstream error', e)
                return
            self.send_response(200)
            self.send_header('Content-Type', 'video/mp4')
            self.send_header('Cache-Control', 'no-store')
            self.send_header('Connection', 'close')
            self.end_headers()
            total = 0
            try:
                while total < 8 * 1024 * 1024:
                    chunk = up.read(65536)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    total += len(chunk)
            except (socket.timeout, ConnectionResetError, BrokenPipeError):
                pass
            print('[proxy] sent bytes', total)
            self.close_connection = True
            return
        self.send_response(404)
        self.send_header('Content-Length', '0')
        self.end_headers()


if __name__ == '__main__':
    login()
    srv = http.server.ThreadingHTTPServer(('127.0.0.1', PORT), Handler)
    print('[serve] http://127.0.0.1:%d/player' % PORT)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    try:
        threading.Event().wait()
    except KeyboardInterrupt:
        pass
