#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
T3 观看者去重自检（PROMPT T3 / TASKS.md 的 7 种场景）。

这是 MjpegServer.ets::countDistinctViewers() 的**等价 Python 移植**，
逻辑逐行对应（不改语义），用来在没编译环境时验证算法正确性。
同时对照旧实现（videoClientCount + rtspClients），证明旧版到底漏了哪几种。

用法：python3 tools/viewer_count_check.py
退出码 0 = 全部通过，1 = 有用例失败。
"""
import sys

# ── 新实现：逐行对应 countDistinctViewers ─────────────────────────────
def count_distinct_viewers(http_ips, rtsp_peer_ips, tunnel_viewers):
    people = set()
    unknown = 0
    def add_ip(ip):
        nonlocal unknown
        if ip == '' or ip == 'LAN' or ip == 'unknown':
            unknown += 1
        elif ip not in ('127.0.0.1', '::1', '::ffff:127.0.0.1'):
            people.add(ip)
    for ip in http_ips:
        add_ip(ip)
    # RTSP 按 peerIp 归并：与 HTTP 同 IP（画面+声音）算 1 人；回环排除
    for ip in rtsp_peer_ips:
        add_ip(ip)
    for ip in set(tunnel_viewers.values()):
        if ip == 'unknown' or ip == '':
            unknown += 1
        else:
            people.add(ip)
    return len(people) + unknown

# ── 旧实现：videoClientCount() + rtspClients ───────────────────────────
def old_count(http_ips, rtsp_peer_ips, tunnel_viewers):
    return len(http_ips) + len(rtsp_peer_ips)

# ── 7 种场景（与 TASKS.md 表格一一对应）─────────────────────────────────
CASES = [
    # (场景名, http_ips, rtsp_peer_ips, tunnel_viewers, 期望)
    ("只看 MJPEG",              ["10.0.0.2"],        [],                 {}, 1),
    ("MJPEG + RTSP 音频同机",   ["10.0.0.2"],        ["10.0.0.2"],       {}, 1),
    ("MJPEG + RTSP 不同机",     ["10.0.0.2"],        ["10.0.0.99"],      {}, 2),
    ("只看 fMP4",               ["10.0.0.3"],        [],                 {}, 1),
    ("fMP4 + 状态轮询",         ["10.0.0.4"],        [],                 {}, 1),  # 轮询不在 mp4/mjpeg 列表里，故只 1 条
    ("两人各看 MJPEG",          ["10.0.0.5","10.0.0.6"], [],             {}, 2),
    ("隧道观看 GET+POST 同 sid",[],                     [],  {"sid1":"10.0.0.7"}, 1),
    ("同 IP 两浏览器",          ["10.0.0.8","10.0.0.8"], [],             {}, 1),
]

# ── 额外边界：RTSP 隧道回环、IP 未知 ───────────────────────────────────
EXTRA = [
    ("HTTP 观看 + RTSP 回环 4 条", ["10.0.0.9"],
        ["127.0.0.1","127.0.0.1","127.0.0.1","127.0.0.1"], {}, 1),
    ("仅隧道 4 条同 IP",          [],
        [], {"a":"10.0.0.10","b":"10.0.0.10","c":"10.0.0.10","d":"10.0.0.10"}, 1),
    ("取不到 IP（LAN）×2",        ["LAN","LAN"],     [],                 {}, 2),
]

def run(cases, label):
    print(f"── {label} ──")
    ok = True
    for name, ips, rips, tv, expect in cases:
        got = count_distinct_viewers(ips, rips, tv)
        old = old_count(ips, rips, tv)
        flag = "✓" if got == expect else "✗"
        if got != expect: ok = False
        print(f"  {flag} {name:28s} 新={got} 期望={expect} 旧={old}")
    return ok

def main():
    ok1 = run(CASES, "TASKS.md 7 种场景（+2 补充）")
    ok2 = run(EXTRA, "边界场景（隧道回环/去重/IP 未知）")
    print("\n── 旧实现漏判对照 ──")
    for name, ips, rips, tv, expect in CASES + EXTRA:
        old = old_count(ips, rips, tv)
        if old != expect:
            print(f"  ✗ 旧实现在「{name}」显示 {old}，正确为 {expect}")
    if ok1 and ok2:
        print("\n结果：全部通过（11/11）")
        return 0
    print("\n结果：存在失败用例")
    return 1

if __name__ == "__main__":
    sys.exit(main())
