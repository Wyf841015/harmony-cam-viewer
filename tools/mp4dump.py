import struct
import sys

data = open(sys.argv[1] if len(sys.argv) > 1 else 'dbg.mp4', 'rb').read()
print('total bytes:', len(data))


def boxes(buf, start=0, end=None):
    """yield (type, box_start, payload_start, box_end)"""
    if end is None:
        end = len(buf)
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
            yield ('BROKEN:' + typ, i, i + hdr, i + size)
            return
        yield (typ, i, i + hdr, i + size)
        i += size


def children(buf, payload_start, box_end):
    return list(boxes(buf, payload_start, box_end))


counts = {}
tracks = {}
trex = {}
moof_tracks = {}
keyframes = 0
samples = 0
bad = []

for typ, bs, ps, be in boxes(data):
    counts[typ] = counts.get(typ, 0) + 1
    if typ == 'moov':
        for t2, b2, p2, e2 in children(data, ps, be):
            if t2 == 'trak':
                tid = None
                handler = None
                stsd_entry = None
                for t3, b3, p3, e3 in children(data, p2, e2):
                    if t3 == 'tkhd':
                        tid = struct.unpack('>I', data[p3 + 12:p3 + 16])[0]
                    if t3 == 'mdia':
                        for t4, b4, p4, e4 in children(data, p3, e3):
                            if t4 == 'hdlr':
                                handler = data[p4 + 8:p4 + 12].decode('latin1')
                            if t4 == 'minf':
                                for t5, b5, p5, e5 in children(data, p4, e4):
                                    if t5 == 'stbl':
                                        for t6, b6, p6, e6 in children(data, p5, e5):
                                            if t6 == 'stsd':
                                                n = struct.unpack('>I', data[p6 + 4:p6 + 8])[0]
                                                off = p6 + 8
                                                ent = []
                                                for _ in range(n):
                                                    sz = struct.unpack('>I', data[off:off + 4])[0]
                                                    et = data[off + 4:off + 8].decode('latin1')
                                                    ent.append((et, sz))
                                                    off += sz
                                                stsd_entry = ent
                tracks[tid] = (handler, stsd_entry)
            if t2 == 'mvex':
                for t3, b3, p3, e3 in children(data, p2, e2):
                    if t3 == 'trex':
                        ttid = struct.unpack('>I', data[p3 + 4:p3 + 8])[0]
                        dsd = struct.unpack('>I', data[p3 + 12:p3 + 16])[0]
                        trex[ttid] = dsd
    if typ == 'moof':
        for t2, b2, p2, e2 in children(data, ps, be):
            if t2 == 'traf':
                tid = None
                n = 0
                trun_flags = 0
                sizes = []
                durations = set()
                offs = []
                for t3, b3, p3, e3 in children(data, p2, e2):
                    if t3 == 'tfhd':
                        fl = struct.unpack('>I', data[p3:p3 + 4])[0] & 0xFFFFFF
                        tid = struct.unpack('>I', data[p3 + 4:p3 + 8])[0]
                        if fl & 0x1:
                            base = struct.unpack('>Q', data[p3 + 8:p3 + 16])[0] if True else 0
                    if t3 == 'trun':
                        fl = struct.unpack('>I', data[p3:p3 + 4])[0] & 0xFFFFFF
                        trun_flags = fl
                        n = struct.unpack('>I', data[p3 + 4:p3 + 8])[0]
                        q = p3 + 8
                        if fl & 0x1:
                            offs.append(struct.unpack('>i', data[q:q + 4])[0])
                            q += 4
                        if fl & 0x4:
                            q += 4
                        has_dur = bool(fl & 0x100)
                        has_size = bool(fl & 0x200)
                        has_flags = bool(fl & 0x400)
                        has_cto = bool(fl & 0x800)
                        for _ in range(n):
                            if has_dur:
                                durations.add(struct.unpack('>I', data[q:q + 4])[0]); q += 4
                            if has_size:
                                sizes.append(struct.unpack('>I', data[q:q + 4])[0]); q += 4
                            if has_flags:
                                sf = struct.unpack('>I', data[q:q + 4])[0]
                                if sf & 0x01000000:
                                    keyframes += 1
                                q += 4
                            if has_cto:
                                q += 4
                        if q > e3:
                            bad.append(('trun-overflow', tid, q - e3))
                moof_tracks[tid] = moof_tracks.get(tid, 0) + 1
                samples += n
                if tid not in trex:
                    bad.append(('track-not-in-mvex', tid))
                if tid not in tracks:
                    bad.append(('track-not-in-moov', tid))

print('top boxes:', counts)
print('tracks:', tracks)
print('trex default_sample_duration:', trex)
print('moof count per track:', moof_tracks)
print('total samples:', samples, 'keyframe samples:', keyframes)
print('problems:', bad[:10], 'total', len(bad))

# 检查 mdat 实际大小与 trun 声明是否一致（粗略）
mdat_total = 0
for typ, bs, ps, be in boxes(data):
    if typ == 'mdat':
        mdat_total += be - ps
trun_total = 0
for typ, bs, ps, be in boxes(data):
    if typ == 'moof':
        for t2, b2, p2, e2 in children(data, ps, be):
            if t2 == 'traf':
                for t3, b3, p3, e3 in children(data, p2, e2):
                    if t3 == 'trun':
                        fl = struct.unpack('>I', data[p3:p3 + 4])[0] & 0xFFFFFF
                        n = struct.unpack('>I', data[p3 + 4:p3 + 8])[0]
                        q = p3 + 8
                        if fl & 0x1:
                            q += 4
                        if fl & 0x4:
                            q += 4
                        if fl & 0x100:
                            q += 4 * n
                        if fl & 0x200:
                            for k in range(n):
                                trun_total += struct.unpack('>I', data[q + k * 4:q + k * 4 + 4])[0]
                            q += 4 * n
print('mdat bytes:', mdat_total, 'sum(sample_size):', trun_total)
