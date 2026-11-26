# DELIVERY（交付说明）— 请由执行 Agent 填写

> 复制本文件到 `project/DELIVERY.md` 后逐项填写，不要留空章节；确实没做的写 `NOT DONE` + 原因。

## 0. 环境

- 鸿蒙 SDK / DevEco 版本：
- `hvigorw` 版本：
- `ohpm install`：成功 / 失败（原因）
- 基线编译（改动前）：`BUILD SUCCESSFUL` / 失败（贴关键错误）

## 1. 改动清单

| # | 文件 | 改动摘要 | 对应任务 |
|---|---|---|---|
| 1 | | | T2 |

## 2. 编译证据

最后一次 `hvigorw assembleHap --no-daemon` 的尾部 20 行：

```
（贴在这里）
```

## 3. 验证记录

| 任务 | A 级（离线） | B 级（真机） | 证据 |
|---|---|---|---|
| T1 隧道 | | | |
| T2 forceIdr | | | |
| T3 计数去重 | | | |
| T4 控制 API | | | |
| T5 live duration | | | |
| T6 回归 | | | |

B 级统一标注 `NOT RUN (需要真机)` 并附可复制命令。

## 4. 回归基线确认

- [ ] fMP4 结构：`ftyp×1 / moov×1 / moof×N / mdat×N`，无 `BROKEN:` box
- [ ] MSE append：全部分片成功，无 `base-data-offset not allowed` / `Failed to prepare video sample`
- [ ] RTSP：OPTIONS/DESCRIBE/SETUP/PLAY 全通，TCP interleaved 4s > 700 包
- [ ] 音频：SDP `m=audio` + `config=1408`，moov 含 `esds/mp4a`
- [ ] `/api/state`：`fps/frameSeq/resolution` 非 0

未验证的项请写明「未验证」，不要默认勾选。

## 5. 未完成 / 风险 / 需要用户侧配合

- 
