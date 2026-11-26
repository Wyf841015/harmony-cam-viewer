/**
 * 麦克风采集（Audio Kit）+ native AAC-LC 编码。
 *
 * 链路：AudioCapturer(16k/mono/S16LE) → PCM → libcamstream_encoder.so 的
 * OH_AudioCodec(AAC) → 裸 AAC 帧（config 帧即 AudioSpecificConfig）。
 * 输出供 RTSP track1（RFC 3640）和 fMP4 音轨复用。
 */
import { audio } from '@kit.AudioKit';
import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import encoderNative from 'libcamstream_encoder.so';
import { Log } from '../common/Log';

const TAG: string = 'AudioSvc';

export interface AacFrame {
  data: ArrayBuffer;
  config: boolean;
}

interface EncoderModule {
  startAudio(sampleRate: number, channels: number, bitrate: number,
    cb: (frame: AacFrame) => void): boolean;
  writePcm(buf: ArrayBuffer): boolean;
  getAsc(): ArrayBuffer;
  stopAudio(): boolean;
  isAudioRunning(): boolean;
}

const native: EncoderModule = encoderNative as EncoderModule;

export class AudioSvc {
  private capturer: audio.AudioCapturer | null = null;
  private active: boolean = false;

  /** 实际采样率/声道，供 SDP 与 fMP4 音轨使用 */
  sampleRate: number = 16000;
  channels: number = 1;
  bitrate: number = 32000;

  /**
   * 真实采集源。默认用 VOICE_COMMUNICATION —— 鸿蒙对这类源会自动开启
   * 回声消除(AEC)+噪声抑制，避免「观看端扬声器 → 手机麦克风」的声学正反馈
   * 啸叫（用户实测：外放观看时啸叫随时间越来越响 = 环路增益被 AGC 越推越高）。
   * 若设备不支持该源导致创建失败，回退到普通 MIC。
   */
  private sourceType: audio.SourceType = audio.SourceType.SOURCE_TYPE_VOICE_COMMUNICATION;

  onFrame: ((frame: AacFrame) => void) | null = null;

  isRunning(): boolean {
    return this.active;
  }

  /** 供 /api/state 展示当前是否启用了带 AEC 的采集源 */
  isEchoCancelled(): boolean {
    return this.sourceType === audio.SourceType.SOURCE_TYPE_VOICE_COMMUNICATION;
  }

  async start(ctx: common.UIAbilityContext): Promise<boolean> {
    if (this.active) { return true; }
    try {
      const perm: Permissions = 'ohos.permission.MICROPHONE';
      const at = abilityAccessCtrl.createAtManager();
      const res = await at.requestPermissionsFromUser(ctx, [perm]);
      if (res.authResults.length === 0 || res.authResults[0] !== 0) {
        Log.warn(TAG, '麦克风权限被拒绝');
        return false;
      }
    } catch (e) {
      Log.warn(TAG, '请求麦克风权限异常: ' + JSON.stringify(e));
      return false;
    }

    const self = this;
    // 先起编码器，再开采集，避免第一包 PCM 无处可去
    const encoderOk: boolean = native.startAudio(this.sampleRate, this.channels, this.bitrate,
      (frame: AacFrame) => {
        if (self.onFrame !== null) { self.onFrame(frame); }
      });
    if (!encoderOk) {
      Log.error(TAG, 'AAC 编码器启动失败');
      return false;
    }

    const options: audio.AudioCapturerOptions = {
      streamInfo: {
        samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
        channels: audio.AudioChannel.CHANNEL_1,
        sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
        encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
      },
      capturerInfo: {
        source: this.sourceType,
        capturerFlags: 0
      }
    };

    try {
      let cap: audio.AudioCapturer | null = null;
      try {
        cap = await new Promise<audio.AudioCapturer>(
          (resolve: (v: audio.AudioCapturer) => void,
            reject: (e: Error) => void) => {
            audio.createAudioCapturer(options,
              (err: BusinessError, capturer: audio.AudioCapturer) => {
                if (err) { reject(new Error(JSON.stringify(err))); return; }
                resolve(capturer);
              });
          });
      } catch (aecErr) {
        /* VOICE_COMMUNICATION 在个别设备/版本上可能创建失败（权限策略或源不支持）。
           回退到普通 MIC，保证音频链路可用 —— 只是失去 AEC，功能不中断。 */
        if (this.sourceType === audio.SourceType.SOURCE_TYPE_VOICE_COMMUNICATION) {
          Log.warn(TAG, 'AEC 采集源创建失败，回退普通 MIC: ' + JSON.stringify(aecErr));
          this.sourceType = audio.SourceType.SOURCE_TYPE_MIC;
          options.capturerInfo.source = audio.SourceType.SOURCE_TYPE_MIC;
          cap = await new Promise<audio.AudioCapturer>(
            (resolve: (v: audio.AudioCapturer) => void,
              reject: (e: Error) => void) => {
              audio.createAudioCapturer(options,
                (err: BusinessError, capturer: audio.AudioCapturer) => {
                  if (err) { reject(new Error(JSON.stringify(err))); return; }
                  resolve(capturer);
                });
            });
        } else {
          throw new Error(JSON.stringify(aecErr));
        }
      }
      if (cap === null) { throw new Error('createAudioCapturer returned null'); }
      this.capturer = cap;
      cap.on('readData', (buf: ArrayBuffer) => {
        native.writePcm(buf);
      });
      await cap.start();
      this.active = true;
      Log.info(TAG, 'AudioCapturer 已启动 16k/mono, 源=' +
        (this.isEchoCancelled() ? 'VOICE_COMMUNICATION(AEC)' : 'MIC(无AEC)'));
      return true;
    } catch (e) {
      Log.error(TAG, 'AudioCapturer 启动失败: ' + JSON.stringify(e));
      native.stopAudio();
      try { await this.capturer?.release(); } catch (e2) {}
      this.capturer = null;
      return false;
    }
  }

  async stop(): Promise<void> {
    if (this.capturer !== null) {
      try { await this.capturer.stop(); } catch (e) {}
      try { await this.capturer.release(); } catch (e) {}
      this.capturer = null;
    }
    this.active = false;
    native.stopAudio();
    Log.info(TAG, '音频采集已停止');
  }

  /** AudioSpecificConfig：SDP fmtp 与 fMP4 esds 都要 */
  asc(): ArrayBuffer {
    return native.getAsc();
  }
}
