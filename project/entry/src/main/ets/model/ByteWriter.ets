/**
 * 字节累加器 —— 替代 Android Fmp4Muxer 里的 ByteArrayOutputStream。
 * 用 number[] 按字节追加，最后 toArrayBuffer()。纯逻辑，可在 Node 验证。
 * 所有多字节写入都是大端（ISO BMFF 规范要求），和 Kotlin ByteBuffer 默认一致。
 */
export class ByteWriter {
  private buf: number[] = [];

  /** 写一个字节（自动截低 8 位） */
  u8(v: number): void { this.buf.push(v & 0xFF); }

  /** 大端 16 位 */
  u16(v: number): void {
    this.buf.push((v >> 8) & 0xFF);
    this.buf.push(v & 0xFF);
  }

  /** 大端 32 位 */
  u32(v: number): void {
    this.buf.push((v >>> 24) & 0xFF);
    this.buf.push((v >>> 16) & 0xFF);
    this.buf.push((v >>> 8) & 0xFF);
    this.buf.push(v & 0xFF);
  }

  /** 写 ASCII 字符串（box type 用） */
  str(s: string): void {
    for (let i = 0; i < s.length; i++) { this.buf.push(s.charCodeAt(i) & 0xFF); }
  }

  /** 写字节数组 */
  bytes(b: ArrayBuffer): void {
    const v: Uint8Array = new Uint8Array(b);
    for (let i = 0; i < v.length; i++) { this.buf.push(v[i]); }
  }

  /** 写 number 数组 */
  nums(b: number[]): void {
    for (let i = 0; i < b.length; i++) { this.buf.push(b[i] & 0xFF); }
  }

  get length(): number { return this.buf.length; }

  /** 取出指定区间的字节（用于回填 box size / trun data_offset） */
  toArray(): number[] { return this.buf.slice(); }

  /** 覆盖写一个 32 位值（回填 size 用） */
  patchU32(offset: number, v: number): void {
    if (offset + 3 >= this.buf.length) { return; }
    this.buf[offset] = (v >>> 24) & 0xFF;
    this.buf[offset + 1] = (v >>> 16) & 0xFF;
    this.buf[offset + 2] = (v >>> 8) & 0xFF;
    this.buf[offset + 3] = v & 0xFF;
  }

  toArrayBuffer(): ArrayBuffer {
    const out: Uint8Array = new Uint8Array(this.buf.length);
    for (let i = 0; i < this.buf.length; i++) { out[i] = this.buf[i]; }
    return out.buffer as ArrayBuffer;
  }

  /** 构造一个完整 box：size(4) + type(4) + payload */
  static box(type: string, payload: number[]): number[] {
    const out: number[] = [];
    const size: number = 8 + payload.length;
    out.push((size >>> 24) & 0xFF, (size >>> 16) & 0xFF, (size >>> 8) & 0xFF, size & 0xFF);
    for (let i = 0; i < 4; i++) { out.push(type.charCodeAt(i) & 0xFF); }
    for (let i = 0; i < payload.length; i++) { out.push(payload[i] & 0xFF); }
    return out;
  }
}
