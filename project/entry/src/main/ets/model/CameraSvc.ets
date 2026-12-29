/**
 * 相机能力封装（Camera Kit）：预览、切镜头、手电筒、变焦、曝光。
 * 只负责"把画面显示出来 + 调参"，编码与推流由后续的服务层负责。
 */
import { camera } from '@kit.CameraKit';
import { image } from '@kit.ImageKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { Log } from '../common/Log';

const TAG: string = 'CameraSvc';

export interface LensInfo {
  hasFront: boolean;
  hasBack: boolean;
}

export interface ProfileItem {
  width: number;
  height: number;
}

export class CameraSvc {
  private mgr: camera.CameraManager | null = null;
  private session: camera.PhotoSession | camera.VideoSession | null = null;
  private input: camera.CameraInput | null = null;
  private preview: camera.PreviewOutput | null = null;
  /** 推流端：把相机画面直接写进 H.264 编码器 surface 的 VideoOutput */
  private videoOut: camera.VideoOutput | null = null;
  /**
   * T7：MJPEG /snapshot.jpg 的 JPEG 帧源。与编码器 VideoOutput 并列的
   * 第二路预览输出（ImageReceiver），1~2fps 节流，不碰编码器 surface 链路。
   */
  private jpegReceiver: image.ImageReceiver | null = null;
  private jpegPreviewOut: camera.PreviewOutput | null = null;
  private jpegLastMs: number = 0;
  /** JPEG 编码质量 30~95（真机实测：预览输出给的是 NV21 裸帧，需要本地编码，因此 quality 可真实生效） */
  jpegQuality: number = 70;
  /** JPEG 打包器（复用，packToData 串行调用） */
  private jpegPacker: image.ImagePacker = image.createImagePacker();
  /** true = 本机会话已挂 JPEG 帧源（仅推流模式） */
  private jpegEnabled: boolean = false;
  /** JPEG 帧回调：(JPEG bytes, w, h)，由 Server.ets 接到 server.pushFrame() */
  onJpegFrame: ((buf: ArrayBuffer, w: number, h: number) => void) | null = null;
  private lens: string = 'back';
  private opened: boolean = false;
  /** 空闲省电时只停编码输出，保留本地预览 */
  private encodingEnabled: boolean = true;
  /** 当前预览实际尺寸 */
  previewW: number = 0;
  previewH: number = 0;

  /** 探测前后置 */
  probeLens(ctx: common.UIAbilityContext): LensInfo {
    try {
      const mgr = camera.getCameraManager(ctx);
      const cams = mgr.getSupportedCameras();
      let front = false;
      let back = false;
      for (const c of cams) {
        if (c.cameraPosition === camera.CameraPosition.CAMERA_POSITION_FRONT) { front = true; }
        if (c.cameraPosition === camera.CameraPosition.CAMERA_POSITION_BACK) { back = true; }
      }
      return { hasFront: front, hasBack: back };
    } catch (e) {
      Log.error(TAG, 'probeLens 失败: ' + JSON.stringify(e));
      return { hasFront: false, hasBack: false };
    }
  }

  /** 该镜头支持的分辨率（去重、按像素降序） */
  supportedSizes(ctx: common.UIAbilityContext, lens: string): ProfileItem[] {
    const out: ProfileItem[] = [];
    try {
      const mgr = camera.getCameraManager(ctx);
      const cam = this.pick(mgr, lens);
      if (cam === null) { return out; }
      // 与推流时的 open() 保持同一场景，否则列表里的尺寸在 NORMAL_VIDEO 下不一定有
      const cap = mgr.getSupportedOutputCapability(cam, camera.SceneMode.NORMAL_VIDEO);
      const seen: Set<string> = new Set<string>();
      for (const p of cap.previewProfiles) {
        const key: string = p.size.width + 'x' + p.size.height;
        if (!seen.has(key)) {
          seen.add(key);
          out.push({ width: p.size.width, height: p.size.height });
        }
      }
      out.sort((a: ProfileItem, b: ProfileItem) => b.width * b.height - a.width * a.height);
    } catch (e) {
      Log.error(TAG, 'supportedSizes 失败: ' + JSON.stringify(e));
    }
    return out;
  }

  private pick(mgr: camera.CameraManager, lens: string): camera.CameraDevice | null {
    const cams = mgr.getSupportedCameras();
    const want: camera.CameraPosition = lens === 'front'
      ? camera.CameraPosition.CAMERA_POSITION_FRONT
      : camera.CameraPosition.CAMERA_POSITION_BACK;
    for (const c of cams) {
      if (c.cameraPosition === want) { return c; }
    }
    return cams.length > 0 ? cams[0] : null;
  }

  isOpen(): boolean {
    return this.opened;
  }

  /**
   * 打开预览：surfaceId 来自 XComponent(SURFACE)。
   * encoderSurfaceId 非空时，额外加一路 VideoOutput 把画面写进 H.264 编码器
   * （推流模式）；为空时保持纯观看端行为，不影响任何现有调用方。
   */
  async open(ctx: common.UIAbilityContext, surfaceId: string, lens: string,
    wantW: number, wantH: number, encoderSurfaceId: string = ''): Promise<boolean> {
    await this.close();
    try {
      const mgr = camera.getCameraManager(ctx);
      this.mgr = mgr;
      const cam = this.pick(mgr, lens);
      if (cam === null) {
        Log.error(TAG, '没有可用相机');
        return false;
      }
      this.lens = lens;
      /* NORMAL_PHOTO 的 capability 没有 videoProfiles，VideoOutput 根本建不出来。
         只有需要编码器输出（推流）时才切 NORMAL_VIDEO，纯预览保持原行为。 */
      const scene: camera.SceneMode = encoderSurfaceId.length > 0
        ? camera.SceneMode.NORMAL_VIDEO : camera.SceneMode.NORMAL_PHOTO;
      const cap = mgr.getSupportedOutputCapability(cam, scene);
      Log.info(TAG, '场景=' + scene + ' 预览档=' + cap.previewProfiles.length
        + ' 视频档=' + cap.videoProfiles.length);
      if (cap.previewProfiles.length === 0) {
        Log.error(TAG, '没有预览 profile');
        return false;
      }
      // 优先选目标尺寸，找不到就选 720p 附近，再不行取第一个
      let best: camera.Profile = cap.previewProfiles[0];
      let bestScore: number = Number.MAX_SAFE_INTEGER;
      for (const p of cap.previewProfiles) {
        const score: number = Math.abs(p.size.width - wantW) + Math.abs(p.size.height - wantH);
        if (score < bestScore) {
          bestScore = score;
          best = p;
        }
      }
      this.previewW = best.size.width;
      this.previewH = best.size.height;

      const input = mgr.createCameraInput(cam);
      await input.open();
      this.input = input;

      const preview = mgr.createPreviewOutput(best, surfaceId);
      this.preview = preview;

      /* 编码输出：profile 必须与编码器配置尺寸一致，否则 VideoOutput 起不来。
         取 videoProfiles 中最接近 wantW×wantH 的一档；没有则跳过编码（预览仍可用）。 */
      if (encoderSurfaceId.length > 0 && cap.videoProfiles.length > 0) {
        let vbest: camera.VideoProfile = cap.videoProfiles[0];
        let vscore: number = Number.MAX_SAFE_INTEGER;
        for (const p of cap.videoProfiles) {
          const score: number = Math.abs(p.size.width - wantW) + Math.abs(p.size.height - wantH);
          if (score < vscore) { vscore = score; vbest = p; }
        }
        try {
          this.videoOut = mgr.createVideoOutput(vbest, encoderSurfaceId);
          Log.info(TAG, '编码 VideoOutput ' + vbest.size.width + 'x' + vbest.size.height);
          /* 注意：VideoOutput.start() 必须在 session.start() 之后调用。
             官方 AVCodec 录制示例（Recorder.ets:384）就是这个顺序；
             提前 start 不会报错，但相机不会往 surface 写帧，编码器零输出。 */
        } catch (e) {
          Log.warn(TAG, 'VideoOutput 创建失败: ' + JSON.stringify(e));
          this.videoOut = null;
        }
      }

      /* T7：JPEG 帧源 —— 第二路预览输出给 ImageReceiver，1~2fps 节流。
         这一步独立于编码器 VideoOutput，不动编码器 surface/帧率/码率。
         官方双路预览做法：createImageReceiver → 拿 surfaceId → createPreviewOutput。
         createImageReceiver 的 size/format 参数不影响实际数据（由相机 profile 决定）。 */
      if (encoderSurfaceId.length > 0) {
        try {
          const jpegSize: image.Size = { width: best.size.width, height: best.size.height };
          const receiver: image.ImageReceiver =
            image.createImageReceiver(jpegSize, image.ImageFormat.JPEG, 4);
          const jpegSurfaceId: string = await receiver.getReceivingSurfaceId();
          const jpegOut: camera.PreviewOutput = mgr.createPreviewOutput(best, jpegSurfaceId);
          receiver.on('imageArrival', () => { this.onJpegArrival(receiver); });
          this.jpegReceiver = receiver;
          this.jpegPreviewOut = jpegOut;
          this.jpegLastMs = 0;
          Log.info(TAG, 'JPEG 帧源已建（第二路预览 ' + jpegSize.width + 'x' + jpegSize.height + '）');
        } catch (e) {
          Log.warn(TAG, 'JPEG 帧源创建失败（MJPEG/快照将无画面）: ' + JSON.stringify(e));
          this.jpegReceiver = null;
          this.jpegPreviewOut = null;
        }
      }

      const session = mgr.createSession(scene) as camera.PhotoSession;
      /* 立刻接管所有权：beginConfig/commitConfig/start 任一步抛错都会进 catch，
         那时如果 session 还是 null，close() 就什么都不会释放 —— 被占用的会话
         留到下次 open() 直接失败（推流端「第二次预览黑屏」的成因）。 */
      this.session = session;
      session.beginConfig();
      session.addInput(input);
      session.addOutput(preview);
      if (this.videoOut !== null) { session.addOutput(this.videoOut); }
      if (this.jpegPreviewOut !== null) { session.addOutput(this.jpegPreviewOut); }
      await session.commitConfig();
      await session.start();
      /* 官方顺序：会话启动后再显式拉起录像输出流，
         这一步才真正让相机开始向编码器 surface 写帧。 */
      if (this.videoOut !== null) {
        try {
          await this.videoOut.start();
          Log.info(TAG, '编码 VideoOutput 已启动');
        } catch (e) {
          Log.warn(TAG, 'VideoOutput start 异常: ' + JSON.stringify(e));
        }
      }
      /* JPEG 第二路预览：session.start() 已把该路 output 一并带起，imageArrival 照常出帧。
         旧代码在此额外调用 PreviewOutput.start()（自 API 11 废弃），真机实测恒抛 7400201
         （见 DELIVERY §"日志噪音"），属无效调用，直接删除；仅按 output 是否存在置位。 */
      this.jpegEnabled = this.jpegPreviewOut !== null;
      if (this.jpegEnabled) {
        Log.info(TAG, 'JPEG 第二路预览随 session 启动');
      }
      this.encodingEnabled = true;
      this.opened = true;
      Log.info(TAG, '预览已开启 ' + this.previewW + 'x' + this.previewH + ' lens=' + lens);
      return true;
    } catch (e) {
      Log.error(TAG, '打开相机失败: ' + JSON.stringify(e));
      await this.close();
      return false;
    }
  }

  /**
   * T7：ImageReceiver 帧到达回调。
   * 节流到 ~2fps（500ms），MJPEG 只需看个大概；取到 JPEG component 后
   * 原样把字节交给 onJpegFrame（→ server.pushJpegFrame），随即 release 图像。
   * 注意：imageArrival 频率由相机预览帧率决定（~30fps），必须节流，
   * 否则 JPEG 内存拷贝会挤占编码器带宽。
   */
  private onJpegArrival(receiver: image.ImageReceiver): void {
    const now: number = Date.now();
    /* 真机 2026-12-27 复现「画面一直卡在第一帧」：
       ImageReceiver 的 maxImages=4，节流期若直接 return、不 readNextImage() 排空队列，
       4 帧填满后相机就停止触发 imageArrival，JPEG 帧源永久停在第一帧。
       因此每次 imageArrival 都必须取帧；节流只跳过编码，并立即 release 归还缓冲。 */
    receiver.readNextImage().then((nextImage: image.Image) => {
      if (this.onJpegFrame === null || now - this.jpegLastMs < 500) {
        nextImage.release().catch(() => {});
        return;
      }
      this.jpegLastMs = now;
      this.encodeJpegFrame(nextImage).then((buf: ArrayBuffer | null) => {
        if (buf !== null && this.onJpegFrame !== null) {
          const w: number = nextImage.size.width;
          const h: number = nextImage.size.height;
          this.onJpegFrame(buf, w, h);
        }
        nextImage.release().catch(() => {});
      }).catch(() => {
        nextImage.release().catch(() => {});
      });
    }).catch(() => { /* readNextImage 失败：帧已过期，忽略 */ });
  }

  /**
   * 真机实测（2026-11-25）：预览输出绑 ImageReceiver 拿到的是 NV21 裸帧
   * （1280×720 buffer = 921600(Y)+460800(UV)+2048(尾对齐)，首字节非 FFD8），
   * 直接下发浏览器无法显示。方案B：NV21 → createPixelMap → ImagePacker → JPEG。
   * 若某机型相机直接输出 JPEG（FFD8 头），则原样透传（零编码开销）。
   */
  private async encodeJpegFrame(nextImage: image.Image): Promise<ArrayBuffer | null> {
    try {
      const comp: image.Component = await nextImage.getComponent(image.ComponentType.JPEG);
      if (comp.byteBuffer === undefined) {
        Log.warn(TAG, 'JPEG编码失败@byteBuffer undefined');
        return null;
      }
      const bb: ArrayBuffer = comp.byteBuffer;
      const all: Uint8Array = new Uint8Array(bb);
      /* 情况1：相机直接给了 JPEG —— 原样透传 */
      if (all.length >= 2 && all[0] === 0xFF && all[1] === 0xD8) { return bb.slice(0); }
      /* 情况2：NV21 裸帧 → PixelMap → JPEG */
      const w: number = nextImage.size.width;
      const h: number = nextImage.size.height;
      const nv21Len: number = w * h * 3 / 2;
      if (all.length < nv21Len) {
        Log.warn(TAG, 'NV21 帧不完整: got ' + all.length + ' need ' + nv21Len);
        return null;
      }
      const nv21: ArrayBuffer = bb.slice(0, nv21Len);
      Log.info(TAG, 'NV21编码: buf=' + all.length + ' nv21=' + nv21Len + ' ' + w + 'x' + h);
      let pixelMap: image.PixelMap | null = null;
      try {
        pixelMap = await image.createPixelMap(nv21, {
          size: { width: w, height: h },
          srcPixelFormat: image.PixelMapFormat.NV21
        });
      } catch (e2) {
        Log.warn(TAG, 'JPEG编码失败@createPixelMap code=' + (e2 as BusinessError).code + ' msg=' + (e2 as BusinessError).message);
        return null;
      }
      try {
        const q: number = Math.max(30, Math.min(95, this.jpegQuality));
        /* 注意：packer 必须每次新建。复用成员实例时 packToData 会抛
           napi "fail to unwrap constructor_"（2026-11-25 真机实测）。 */
        const packer: image.ImagePacker = image.createImagePacker();
        const jpeg: ArrayBuffer = await packer.packToData(pixelMap, { format: 'image/jpeg', quality: q });
        packer.release().catch(() => {});
        return jpeg;
      } catch (e3) {
        Log.warn(TAG, 'JPEG编码失败@packToData code=' + (e3 as BusinessError).code + ' msg=' + (e3 as BusinessError).message);
        return null;
      } finally {
        pixelMap.release().catch(() => {});
      }
    } catch (e) {
      Log.warn(TAG, 'JPEG编码失败@component code=' + (e as BusinessError).code + ' msg=' + (e as BusinessError).message);
      return null;
    }
  }

  async close(): Promise<void> {
    try {
      if (this.session !== null) {
        await this.session.stop();
        await this.session.release();
      }
    } catch (e) {
      Log.warn(TAG, '停止会话异常');
    }
    try { await this.preview?.release(); } catch (e) {}
    try { await this.videoOut?.release(); } catch (e) {}
    try { await this.jpegPreviewOut?.release(); } catch (e) {}
    try { this.jpegReceiver?.release(); } catch (e) {}
    try { this.jpegPacker.release(); } catch (e) {}
    try { await this.input?.close(); } catch (e) {}
    this.session = null;
    this.preview = null;
    this.videoOut = null;
    this.jpegPreviewOut = null;
    this.jpegReceiver = null;
    this.jpegEnabled = false;
    this.input = null;
    this.opened = false;
    this.encodingEnabled = true;
  }

  /**
   * 空闲省电：停/恢复 VideoOutput，不加减相机预览。
   * 注意 stop() 后编码器 surface 不再收到帧，但编码器实例保持运行，
   * 有人观看时 start() 即可秒级恢复，不用重建相机会话。
   */
  setEncodingEnabled(on: boolean): void {
    if (this.videoOut === null || this.encodingEnabled === on) { return; }
    try {
      if (on) { this.videoOut.start(); }
      else { this.videoOut.stop(); }
      this.encodingEnabled = on;
      Log.info(TAG, '编码输出 ' + (on ? '已恢复' : '已暂停'));
    } catch (e) {
      Log.warn(TAG, '切换编码输出失败: ' + JSON.stringify(e));
    }
  }

  /** T7：JPEG 帧源是否已就绪（供 /api/state 展示，判断 /video 是否有画面） */
  isJpegSourceReady(): boolean { return this.jpegEnabled && this.jpegReceiver !== null; }

  /**
   * 补光：相机运行时必须走 session.setFlashMode（闪光灯常亮）。
   * cameraManager.setTorchMode 在相机已打开时必抛 7400102「Operation not allowed」
   * （真机 2026-11-25 复现，官方文档明确相机与手电筒互斥）。
   * 只有相机未打开（纯手电筒场景）才用 cameraManager.setTorchMode。
   */
  setTorch(on: boolean): boolean {
    try {
      if (this.session !== null) {
        const mode: camera.FlashMode = on
          ? camera.FlashMode.FLASH_MODE_ALWAYS_OPEN : camera.FlashMode.FLASH_MODE_CLOSE;
        if (!this.session.isFlashModeSupported(mode)) {
          Log.warn(TAG, '补光失败: 当前会话不支持 FlashMode=' + mode);
          return false;
        }
        this.session.setFlashMode(mode);
        Log.info(TAG, '补光（会话闪光灯）' + (on ? '开' : '关'));
        return true;
      }
      if (this.mgr === null) {
        Log.warn(TAG, '补光失败: 相机管理器未就绪');
        return false;
      }
      if (!this.mgr.isTorchSupported()) {
        Log.warn(TAG, '补光失败: isTorchSupported=false');
        return false;
      }
      const mode: camera.TorchMode = on ? camera.TorchMode.ON : camera.TorchMode.OFF;
      if (!this.mgr.isTorchModeSupported(mode)) {
        Log.warn(TAG, '补光失败: TorchMode.' + (on ? 'ON' : 'OFF') + ' 不被支持');
        return false;
      }
      this.mgr.setTorchMode(mode);
      Log.info(TAG, '补光（手电筒）' + (on ? '开' : '关'));
      return true;
    } catch (e) {
      Log.error(TAG, '手电筒设置失败: ' + JSON.stringify(e));
      return false;
    }
  }

  torchSupported(): boolean {
    try {
      if (this.session !== null) {
        return this.session.hasFlash() &&
          this.session.isFlashModeSupported(camera.FlashMode.FLASH_MODE_ALWAYS_OPEN);
      }
      if (this.mgr === null) { return false; }
      return this.mgr.isTorchSupported();
    } catch (e) {
      return false;
    }
  }

  zoomRange(): number[] {
    try {
      if (this.session === null) { return [1, 1]; }
      const r: number[] = this.session.getZoomRatioRange();
      return r.length >= 2 ? [r[0], r[1]] : [1, 1];
    } catch (e) {
      return [1, 1];
    }
  }

  setZoom(ratio: number): void {
    try { this.session?.setZoomRatio(ratio); } catch (e) {}
  }

  exposureRange(): number[] {
    try {
      if (this.session === null) { return [-4, 4]; }
      const r: number[] = this.session.getExposureBiasRange();
      return r.length >= 2 ? [r[0], r[1]] : [-4, 4];
    } catch (e) {
      return [-4, 4];
    }
  }

  setExposureBias(v: number): void {
    try { this.session?.setExposureBias(v); } catch (e) {}
  }
}
