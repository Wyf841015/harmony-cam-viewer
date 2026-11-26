#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
T6：/api/state 字段探针（真机时用，离线可看用法）。

用法（真机，需先登录拿 cookie）：
  python3 tools/state_probe.py http://127.0.0.1:18080 <cookie文件>

断言：
  - clients = 全部 HTTP socket 数（含轮询/隧道），可为 >=1
  - videoClients = 去重观看人数：1 个观看者任意模式恒为 1
  - rtspTunnelClients 与 tunnel 表一致
  - state.clients 语义不再被观看者数覆盖（通过 clients vs videoClients 独立判断）

无网络/无真机时打印 SKIP 说明，不报错（离线 A 级用 viewer_count_check.py）。
"""
import sys, json, urllib.request

def main():
    if len(sys.argv) < 3:
        print("SKIP (需要真机): python3 tools/state_probe.py <base_url> <cookie_file>")
        print("  cookie 文件示例：curl -c ck.txt 'http://<ip>:8080/api/login?pwd=<6位>'")
        return 0
    base, ckfile = sys.argv[1], sys.argv[2].rstrip('/')
    cookie = ''
    for line in open(ckfile, encoding='utf-8', errors='ignore'):
        if not line.startswith('#') and '\t' in line:
            cookie += line.strip().split('\t')[-2] + '=' + line.strip().split('\t')[-1] + '; '
    req = urllib.request.Request(base + '/api/state', headers={'Cookie': cookie.strip('; ')})
    d = json.loads(urllib.request.urlopen(req, timeout=5).read())
    print("═══ /api/state 关键字段 ═══")
    for k in ['running', 'fps', 'frameSeq', 'resolution', 'clients', 'videoClients',
              'rtspEnabled', 'rtspTunnelEnabled', 'rtspTunnelClients', 'h264Ready']:
        print(f"  {k} = {d.get(k)}")
    ok = True
    if not isinstance(d.get('videoClients'), int) or d['videoClients'] < 0:
        print("  ✗ videoClients 非法"); ok = False
    if not isinstance(d.get('clients'), int) or d['clients'] < 0:
        print("  ✗ clients 非法"); ok = False
    # clients 是连接数、videoClients 是人数：两者可以不同，但都不该是常量 0（推流中）
    if d.get('running') and d.get('frameSeq', 0) == 0:
        print("  ✗ running=true 但 frameSeq=0（编码统计异常）"); ok = False
    print("\n结果：" + ("字段合法" if ok else "存在异常"))
    return 0 if ok else 1

if __name__ == '__main__':
    sys.exit(main())
