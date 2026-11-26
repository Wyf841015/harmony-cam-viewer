declare const Component: any;
declare const Entry: any;
declare const State: any;
declare const Prop: any;
declare const Link: any;
declare const Observed: any;
declare const ObjectLink: any;
declare const Watch: any;
declare const Builder: any;
declare const BuilderParam: any;
declare const Styles: any;
declare const Extend: any;
declare const Provide: any;
declare const Consume: any;
declare const Require: any;
declare const Track: any;
declare const Reusable: any;
declare const Local: any;
declare const Param: any;
declare const Once: any;
declare const Event: any;
declare const Monitor: any;
declare const Computed: any;
declare const Type: any;
declare const Concurrent: any;
declare const Sendable: any;
declare const AnimatableExtend: any;
declare const CustomDialog: any;
declare const Preview: any;
declare const StorageProp: any;
declare const StorageLink: any;
declare const StateStyles: any;
declare const LocalBuilder: any;
declare const MotionPath: any;
declare const ReusableV2: any;
declare const ComponentV2: any;
declare const Provider: any;
declare const Consumer: any;
declare const Require: any;

// ── ArkUI / Ability 全局（项目直接使用，不经 import）──
declare function px2vp(v: number): number;
declare function vp2px(v: number): number;
declare function fp2px(v: number): number;
declare function px2fp(v: number): number;
declare function px2lpx(v: number): number;
declare function lpx2px(v: number): number;
interface GlobalStateContainer {
  // 真实 SDK 声明为 T | undefined；ArkTS 编译器允许把它直接当 T 用，
  // 为减少假阳性这里按 T 声明（若要检查空值风险，改回 T | undefined）
  get<T>(key: string): T;
  get<T>(key: string, def: T): T;
  set<T>(key: string, val: T): boolean;
  setOrCreate<T>(key: string, val: T): void;
  has(key: string): boolean;
  delete(key: string): boolean;
  keys(): string[];
  clear(): boolean;
  link<T>(key: string, def?: T): any;
  prop<T>(key: string, def?: T): any;
  setAndLink<T>(key: string, val: T): any;
  setAndProp<T>(key: string, val: T): any;
}
declare const AppStorage: GlobalStateContainer;
declare const LocalStorage: GlobalStateContainer;
declare const PersistentStorage: GlobalStateContainer;
declare const Environment: any;
declare const UserStorage: GlobalStateContainer;
// BusinessError 由真实 @ohos.base 提供（此处不可重复声明，会干扰 AsyncCallback 推断）
declare const emitter: any;
declare const promptAction: any;
declare const animateTo: any;
declare const curve: any;
declare const globalThis: any;
declare const window: any;
declare const getContext: any;
declare function $r(a: any, b?: any, c?: any): any;
declare function $rawfile(a: string): any;
type ResourceStr = string | any;
// OpenHarmony 的 .d.ts 使用 ArkTS 专有标量类型 int/double 等，TS 内建没有
// （缺了它们，声明文件内部会报 4000+ 个 Cannot find name 'int'，
//   连锁让第三方类型退化成 any，项目侧推断随之失效）
type int = number;
type double = number;
type float = number;
type long = number;
type short = number;
type byte = number;
type char = string;
type uint = number;
// console 由 TS lib 与 OpenHarmony 声明提供，此处不可重复声明
declare const setTimeout: (fn: () => void, ms?: number, ...a: any[]) => number;
declare const clearTimeout: (id?: number) => void;
declare const setInterval: (fn: () => void, ms?: number, ...a: any[]) => number;
declare const clearInterval: (id?: number) => void;
declare class XComponentController {
  constructor();
  getXComponentSurfaceId(): string;
  setXComponentSurfaceSize(o: any): void;
  onSurfaceCreated(surfaceId: string, xcomponentId?: string): void;
  onSurfaceChanged(surfaceId: string, rect?: any): void;
  onSurfaceDestroyed(surfaceId: string): void;
}
declare class XComponent { }
interface UIContext { animateTo(o: any): void; getPromptAction(): any; showAlertDialog(o: any): void; }
