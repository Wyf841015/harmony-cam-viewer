"""严格校验 fMP4 结构（ISO/IEC 14496-12）。

用法: python tools/mp4check.py dbg.mp4
"""
import struct
import sys


def box_iter(buf, start, end):
    i = start
    while i + 8 <= end:
        size = struct.unpack('>I', buf[i:i + 4])[0]
        typ = buf[i + 4:i + 8].decode('latin1', 'replace')
        hdr = 8
        if size == 1:
            size = struct.unpack('>Q', buf[i + 8:i + 16])[0]
            hdr = 16
        elif size == 0:
            size = end - i
        if size < hdr or i + size > end:
            return
        yield (typ, i, i + hdr, i + size)
        i += size


def find(buf, start, end, name):
    for typ, bs, ps, be in box_iter(buf, start, end):
        if typ == name:
            return ps, be
    return None


SIZE_SPEC = {
    'mvhd': 100, 'tkhd': 84, 'mdhd': 24, 'mfhd': 8, 'trex': 24,
    'tfhd': 8, 'tfdt': 8, 'vmhd': 12, 'smhd': 8, 'stts': 8,
    'stsc': 8, 'stsz': 12, 'stco': 8,
}


def check_sizes(buf, start, end, report):
    for typ, bs, ps, be in box_iter(buf, start, end):
        payload = be - ps
        want = SIZE_SPEC.get(typ)
        if want is not None and payload != want:
            report.append('%s payload %d != %d' % (typ, payload, want))
        if typ in ('moov', 'trak', 'mdia', 'minf', 'stbl', 'mvex', 'dinf', 'edts'):
            check_sizes(buf, ps, be, report)


def main(path):
    data = open(path, 'rb').read()
    print('file:', path, len(data), 'bytes')
    top = {}
    order = []
    for typ, bs, ps, be in box_iter(data, 0, len(data)):
        top[typ] = top.get(typ, 0) + 1
        order.append(typ)
    print('top-level:', top, 'first:', order[:4])

    moov = find(data, 0, len(data), 'moov')
    if moov is None:
        print('FAIL: no moov')
        return
    mps, mpe = moov

    mvhd = find(data, mps, mpe, 'mvhd')
    if mvhd:
        vp, ve = mvhd
        print('mvhd payload:', ve - vp, 'bytes (spec 100)')
        ver = data[vp]
        if ver == 0:
            creation, mod, ts, dur, rate = struct.unpack('>IIIII', data[vp + 4:vp + 24])
            vol = struct.unpack('>H', data[vp + 24:vp + 26])[0]
            next_track = struct.unpack('>I', data[ve - 4:ve])[0]
            print('  version=0 timescale=%d duration=%d rate=0x%08x volume=0x%04x next_track=%d'
                  % (ts, dur, rate, vol, next_track))
            if ts == 0:
                print('  FAIL: mvhd timescale is 0')
            if rate != 0x00010000:
                print('  FAIL: mvhd rate not 1.0')

    tracks = {}
    for typ, bs, ps, be in box_iter(data, mps, mpe):
        if typ != 'trak':
            continue
        tkhd = find(data, ps, be, 'tkhd')
        mdia = find(data, ps, be, 'mdia')
        if not (tkhd and mdia):
            print('FAIL: trak missing tkhd/mdia')
            continue
        kp, ke = tkhd
        print('trak tkhd payload:', ke - kp, '(spec 84)')
        ver = data[kp]
        tid = struct.unpack('>I', data[kp + 12:kp + 16])[0]
        w = struct.unpack('>I', data[ke - 8:ke - 4])[0] / 65536.0
        h = struct.unpack('>I', data[ke - 4:ke])[0] / 65536.0
        mp, me = mdia
        mdhd = find(data, mp, me, 'mdhd')
        hdlr = find(data, mp, me, 'hdlr')
        ts = None
        if mdhd:
            ts = struct.unpack('>I', data[mdhd[0] + 12:mdhd[0] + 16])[0]
        handler = data[hdlr[0] + 8:hdlr[0] + 12].decode('latin1') if hdlr else '?'
        print('  track_id=%d handler=%r timescale=%s size=%.0fx%.0f' % (tid, handler, ts, w, h))
        if handler not in ('vide', 'soun'):
            print('  FAIL: bad handler type')
        # stsd
        minf = find(data, mp, me, 'minf')
        if minf:
            stbl = find(data, minf[0], minf[1], 'stbl')
            if stbl:
                stsd = find(data, stbl[0], stbl[1], 'stsd')
                if stsd:
                    n = struct.unpack('>I', data[stsd[0] + 4:stsd[0] + 8])[0]
                    off = stsd[0] + 8
                    ent = []
                    for _ in range(n):
                        sz = struct.unpack('>I', data[off:off + 4])[0]
                        et = data[off + 4:off + 8].decode('latin1')
                        ent.append((et, sz))
                        off += sz
                    print('  stsd entries:', ent)
                    if handler == 'vide' and ent and ent[0][0] != 'avc1':
                        print('  FAIL: video entry not avc1')
                    if handler == 'soun' and ent and ent[0][0] != 'mp4a':
                        print('  FAIL: audio entry not mp4a')
                    # 校验 avcC：numSPS / numPPS 与实际长度必须自洽
                    idx = data.find(b'avcC', stsd[0], stsd[1])
                    if idx > 0:
                        acs = idx + 4
                        nsps = data[acs + 5] & 0x1F
                        p = acs + 6
                        lens = []
                        for _ in range(nsps):
                            ln = struct.unpack('>H', data[p:p + 2])[0]
                            lens.append(ln)
                            p += 2 + ln
                        npps = data[p]
                        p += 1
                        plens = []
                        for _ in range(npps):
                            ln = struct.unpack('>H', data[p:p + 2])[0]
                            plens.append(ln)
                            p += 2 + ln
                        print('  avcC: numSPS=%d lens=%s numPPS=%d plens=%s consumed=%d'
                              % (nsps, lens, npps, plens, p - acs))
                        if npps > 4:
                            print('  FAIL: avcC numPPS 异常 =', npps)
        tracks[tid] = handler

    mvex = find(data, mps, mpe, 'mvex')
    trex = {}
    if mvex:
        for typ, bs, ps, be in box_iter(data, mvex[0], mvex[1]):
            if typ == 'trex':
                tid = struct.unpack('>I', data[ps + 4:ps + 8])[0]
                dsd = struct.unpack('>I', data[ps + 12:ps + 16])[0]
                trex[tid] = dsd
    print('trex:', trex)
    for tid in tracks:
        if tid not in trex:
            print('  FAIL: track %d 未在 mvex/trex 声明' % tid)

    size_bad = []
    check_sizes(data, mps, mpe, size_bad)
    print('box payload size problems:', size_bad if size_bad else 'none')

    # moof 校验
    moof_tracks = {}
    seqs = []
    problems = []
    sample_total = 0
    size_sum = 0
    for typ, bs, ps, be in box_iter(data, 0, len(data)):
        if typ != 'moof':
            continue
        mfhd = find(data, ps, be, 'mfhd')
        if mfhd:
            seqs.append(struct.unpack('>I', data[mfhd[0] + 4:mfhd[0] + 8])[0])
        for t2, b2, p2, e2 in box_iter(data, ps, be):
            if t2 != 'traf':
                continue
            tfhd = find(data, p2, e2, 'tfhd')
            tfdt = find(data, p2, e2, 'tfdt')
            trun = find(data, p2, e2, 'trun')
            if not (tfhd and trun):
                problems.append('traf missing tfhd/trun')
                continue
            fl = struct.unpack('>I', data[tfhd[0]:tfhd[0] + 4])[0] & 0xFFFFFF
            tid = struct.unpack('>I', data[tfhd[0] + 4:tfhd[0] + 8])[0]
            moof_tracks[tid] = moof_tracks.get(tid, 0) + 1
            if tid not in tracks:
                problems.append('track %d 不在 moov' % tid)
            tfl = struct.unpack('>I', data[trun[0]:trun[0] + 4])[0] & 0xFFFFFF
            n = struct.unpack('>I', data[trun[0] + 4:trun[0] + 8])[0]
            q = trun[0] + 8
            doff = None
            if tfl & 0x1:
                doff = struct.unpack('>i', data[q:q + 4])[0]
                q += 4
            if tfl & 0x4:
                q += 4
            per = 0
            if tfl & 0x100:
                per += 4
            if tfl & 0x200:
                per += 4
            if tfl & 0x400:
                per += 4
            if tfl & 0x800:
                per += 4
            need = q + per * n
            if need != trun[1]:
                problems.append('trun 字段长度不符 flags=0x%x n=%d 需 %d 实际 %d'
                                % (tfl, n, need - trun[0], trun[1] - trun[0]))
            # 校验 data_offset 指向 moof 之后
            if doff is not None:
                target = bs + doff
                mdat = find(data, be, be + 8 + 8 + 1, 'mdat')
                # mdat 紧跟在 moof 后面
                mdt = data[be + 4:be + 8].decode('latin1') if be + 8 <= len(data) else ''
                if doff <= 0 or doff >= (len(data) - bs):
                    problems.append('data_offset 越界 %d' % doff)
            # 累加样本大小
            if tfl & 0x200:
                qq = q
                if tfl & 0x100:
                    qq += 4
                for k in range(n):
                    size_sum += struct.unpack('>I', data[qq + k * per:qq + k * per + 4])[0]
            sample_total += n

    mdat_bytes = sum(be - ps for typ, bs, ps, be in box_iter(data, 0, len(data)) if typ == 'mdat')
    print('moof per track:', moof_tracks, 'samples:', sample_total)
    print('mdat payload:', mdat_bytes, 'sum(sample_size):', size_sum,
          'diff:', mdat_bytes - size_sum)
    if seqs:
        print('mfhd seq: first=%d last=%d count=%d' % (seqs[0], seqs[-1], len(seqs)))
        nonmono = sum(1 for a, b in zip(seqs, seqs[1:]) if b != a + 1)
        if nonmono:
            print('  WARN: 序号不连续次数 =', nonmono)
    print('problems:', problems[:6], 'total', len(problems))


main(sys.argv[1] if len(sys.argv) > 1 else 'dbg.mp4')
