import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0000;

/** 统一日志前缀，方便在 hilog 里按 CamStream 过滤 */
export class Log {
  static info(tag: string, msg: string): void {
    hilog.info(DOMAIN, 'CamStream:' + tag, '%{public}s', msg);
  }
  static warn(tag: string, msg: string): void {
    hilog.warn(DOMAIN, 'CamStream:' + tag, '%{public}s', msg);
  }
  static error(tag: string, msg: string): void {
    hilog.error(DOMAIN, 'CamStream:' + tag, '%{public}s', msg);
  }
  static debug(tag: string, msg: string): void {
    hilog.debug(DOMAIN, 'CamStream:' + tag, '%{public}s', msg);
  }
}
