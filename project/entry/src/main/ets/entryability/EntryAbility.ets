import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { preferences } from '@kit.ArkData';
import { emitter } from '@kit.BasicServicesKit';
import { ThemeStore } from '../common/Theme';
import { DeeplinkCache } from '../common/Constants';
import { TlsSettings } from '../model/TlsSettings';

const TAG = 'CamStream';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x0000, TAG, 'Ability onCreate');
    ThemeStore.init(this.context);
    /* 启动即加载内置公共根 CA + 用户 TLS 设置，保证任何 TLS 连接前策略已生效 */
    TlsSettings.init(this.context).catch(() => {});
    this.consumeDeeplink(want);
  }

  /**
   * App 已在后台时，外部再次用 camstream://connect?... 拉起走这里。
   * 不处理的话会「启动了但没反应」——和安卓 onNewIntent 同一个坑。
   */
  onNewIntent(want: Want): void {
    hilog.info(0x0000, TAG, 'Ability onNewIntent');
    this.consumeDeeplink(want);
  }

  /**
   * 解析外部唤起的 url/pwd/proto，写进 AppStorage 交给 Connect 页填入输入框。
   * 注意只填不自动连：第三方 App 想借本 App 访问摄像头，得用户亲眼点「连接」。
   */
  private consumeDeeplink(want: Want): void {
    let url: string = '';
    let pwd: string = '';
    let proto: string = 'auto';
    /* 形式一：hdc aa start -b ... -a ... --pi url=... 或 WantAgent，参数在 parameters */
    const p: Record<string, Object> = want.parameters as Record<string, Object>;
    if (p !== undefined && p !== null) {
      url = typeof p['url'] === 'string' ? p['url'] as string : '';
      pwd = typeof p['pwd'] === 'string' ? p['pwd'] as string : '';
      proto = typeof p['proto'] === 'string' ? p['proto'] as string : 'auto';
    }
    /* 形式二：camstream://connect?url=...&pwd=...&proto=...，参数在 uri 的 query 里 */
    const uri: string = want.uri ?? '';
    if (url.trim().length === 0 && uri.length > 0) {
      const q: number = uri.indexOf('?');
      if (q >= 0) {
        const pairs: string[] = uri.substring(q + 1).split('&');
        for (const kv of pairs) {
          const eq: number = kv.indexOf('=');
          if (eq <= 0) { continue; }
          const key: string = kv.substring(0, eq);
          const val: string = decodeURIComponent(kv.substring(eq + 1));
          if (key === 'url') { url = val; }
          else if (key === 'pwd') { pwd = val; }
          else if (key === 'proto') { proto = val; }
        }
      }
    }
    if (url.trim().length === 0) { return; }
    /* 用静态缓存跨阶段传递（AppStorage 在 onCreate 阶段不可靠，真机实测会被 UI 初始化覆盖） */
    DeeplinkCache.params = JSON.stringify({ url: url, pwd: pwd, proto: proto });
    /* 标记：本次是外部唤起，onWindowStageCreate 据此直接进 Connect 页，
       否则勾了「记住模式=server」时会停在推流页，带参进来就白搭了 */
    DeeplinkCache.active = true;
    hilog.info(0x0000, TAG, '外部唤起参数已接收 proto=%{public}s', proto);

    /* 应用正在前台、Connect 页已打开：只写 AppStorage 页面收不到，
       发一条 emitter 事件通知它立即读取。 */
    try {
      const data: emitter.EventData = { data: {} };
      emitter.emit('cam_deeplink_event', data);
    } catch (e) {
      hilog.warn(0x0000, TAG, '发送唤起事件失败（不影响冷启动路径）');
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // 「记住我的选择」开启时直接进上次的界面，不再经过启动页
    let page: string = 'pages/ModeSelect';
    /* 外部唤起优先：带 url 进来直接去连接页，忽略「记住模式」 */
    if (DeeplinkCache.active) {
      page = 'pages/Connect';
      DeeplinkCache.active = false; // 一次性：消费后复位，别影响后续正常冷启动
    } else {
      try {
        const pref = preferences.getPreferencesSync(this.context, { name: 'camstream' });
        const remember: boolean = pref.getSync('remember_mode', false) as boolean;
        const last: string = pref.getSync('last_mode', '') as string;
        if (remember && last === 'client') { page = 'pages/Connect'; }
        if (remember && last === 'server') { page = 'pages/Server'; }
      } catch (e) {
        page = 'pages/ModeSelect';
      }
    }

    windowStage.loadContent(page, (err) => {
      if (err.code) {
        hilog.error(0x0000, TAG, 'loadContent 失败: %{public}s', JSON.stringify(err));
        return;
      }
      // 全屏沉浸：内容延伸到状态栏/导航条下，由各页面自己避让安全区
      const win: window.Window = windowStage.getMainWindowSync();
      /* 显式开启沉浸（内容延伸到系统栏下），避免历史关闭状态残留 */
      try { win.setImmersiveModeEnabledState(true); } catch (e) {}
      win.setWindowLayoutFullScreen(true).catch(() => {});
      // 状态栏图标明暗跟随应用主题（沉浸式下不会自动跟随系统）
      ThemeStore.attachWindow(win);
    });
  }

  onWindowStageDestroy(): void {
    hilog.info(0x0000, TAG, 'Ability onWindowStageDestroy');
  }

  onDestroy(): void {
    hilog.info(0x0000, TAG, 'Ability onDestroy');
  }
}
