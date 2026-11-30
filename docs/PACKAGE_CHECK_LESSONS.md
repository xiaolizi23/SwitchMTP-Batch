# 卡带镜像深度检查的经验与口径

本文件沉淀一次真实卡带镜像排查的结论，供后续维护 `PackageInspector` / `DeepVerifier`
参考。文中不记录具体游戏名与游戏库体积，只保留可复用的判断口径。

案例：一张大容量卡带版 XCI，外层容器结构正常，曾被两套工具判成「内容可能被修改 /
Hash error」，逐层排查后确认是**工具口径问题**，实机安装与 DLC 均正常。

---

## 1. 卡带不是「一个包」，是「多层内容的组合」

`PackageInspector.inspectCartridge` 只做「根 HFS0 → secure HFS0 → 数 NCA/CNMT/ticket」，
随后交给 `DeepVerifier` 逐 NCA 验签。对普通 NSP 够用，对卡带版容易给出误导结论。

一次典型的卡带版构成：

| 层 | 性质 |
|---|---|
| 本体 Program | 实体数据，卡上直读 |
| 更新 Patch | `Distribution=Download`，BKTR 补丁 RomFS，依赖本体 |
| DLC 授权 | 只有 ticket + 百 KB 级 NCA，通常没有实际内容 |

处理原则：

- XCI 结果按 NCA 头的 **Content Type** 分组呈现（本体 / 更新 / DLC 授权），
  每层给 NCA 数与字节数，而不是只给一个总数。
- 主机「数据管理」的占用与镜像字节不是同一口径，UI 要解释差值，不要让用户
  误以为文件缺失。

## 2. NCA 头校验需要 `header_key`，但不需要 titlekey

NCA 头的 Content Type、Key Generation、section 区间位于 `header_key` 加密区。
**它不是明文**：没有 `header_key` 时连 Content Type 都读不出来；但这一层只依赖
`header_key`，不需要每个标题的 titlekey。

因此「无密钥也能做 NCA 头层校验」这个说法不成立，正确口径是：

- 有 `prod.keys`（至少含 `header_key`）：可以解析每个 `.nca` 的 0xC00 头，
  拿到 content type、key generation、section 区间；
- 若 `section.start + section.size > 该 NCA 在容器内的可用长度`，先标
  `note`（"该层依赖更新层补齐，常见于卡带版"），而不是让哈希失败直接决定红色；
- 只有「无补丁层可补齐、且越界落在本体层」时才升级为 warning。

## 3. DLC 授权 ≠ DLC 内容

卡带版 DLC 标题通常只有 `.tik` + 百 KB 级 NCA。实机里「付费新增内容」已打勾，
但 DLC 页只有授权，真正的关卡数据在更新层与本体层。

文案与判定：

- UI 用「含 DLC 授权（内容随本体/更新层提供）」，不要简写成「含 DLC」；
- 深度检查里 DLC NCA 标「可验签、不可逐 NCA 验内容」；
- 除非缺 ticket，否则不做「DLC 缺失」的红判定。

## 4. 同标题多份必须做差异比对

真实库里常有两份同标题镜像：一份带 DLC、一份不带，或本体版本不同。结构上两份
都能过，于是「没报错」。

原则：

- 分组键不要只用显示名，至少用 `(titleID, version)`；同一组内出现多份不同
  版本/不同镜像的本体时，给「多份本体」提示；
- 组内做差异表：DLC 标题数、NCA 数与总字节、更新版本；
- 「同名、内容不同」要显式提示二选一，不要静默合并。

## 5. 版本号优先读包内 NACP，不要维护全局硬编码对照表

`[v720896]` 这类 build 号对用户没有意义，但**不建议**做「build → 官方版本」的
全局硬编码表：版本数量大、区域多、持续新增，维护成本高且必然过期。

正确做法：

- 从 Control NCA 里的 NACP 读 `display_version`（本项目的 `NacpVersionReader`
  读偏移 `0x3060`、长度 16），得到主机界面看到的点分版本；
- 读不到再退回文件名里的手写版本，最后才显示内部 build 号；
- 对照表最多做「已知标题的本地缓存」，且必须标明来源与更新时间，不能当成
  全局事实。

## 6. 安装后核对不要用字节相等

SD 上的本体 NCA 是 NAX0 加密容器（前 0x4000 头），与镜像 NCA 逐字节比对永远不等：

- 镜像 NCA 与实装 NCA 通常差 0x4000；
- `installed` 侧只比 `(titleID, version, size±0x4000)`，UI 用「差值」而不是
  「不一致」措辞；
- 需要真正一致性证明时走 DBI 的逐 NCA 验签结果，而不是主机侧哈希。

## 7. 传输错误与包错误必须分开

USB 层的 `LIBUSB_ERROR_IO` 属于线缆/端口问题，不是包坏。

原则：

- libusb 错误归类为「传输/线缆」，结论里不出现「包可能损坏」；
- 断点续传按 chunk 级 checkpoint，重连后从已确认写入的字节继续；
- 连续三次 IO 错误时提示换线/换口。

## 8. 深度检查的启用策略

- 无 `prod.keys`：只到「容器 + NCA 头」层，verdict 保持 `unverified`，不要冒充
  已验证；
- 有 `prod.keys`：逐 NCA 验签 + 内容哈希；带 BKTR 补丁的镜像，离线缺少本体
  RomFS 时只能验到 NCA 头部，补丁内容要实机安装确认，不能判红；
- base + patch 联合验证已实现：先保留同组本体 NCA，再按 Title ID 把本体 RomFS
  作为补丁的 base 做虚拟读取。补丁能验到 Superblock 与 IVFC Level 0–4；
- **IVFC Level 5 数据层是当前上限**：真实卡带更新层普遍在这一层对不上，XCI 内
  联合路径与独立 `--basenca` 结果一致。此时只能给「签名通过 · 补丁内容未确认」，
  不能判红，也不能冒充全绿；补丁是否可用仍以 DBI 实机安装为准。

## 9. 建议补进 TROUBLESHOOTING 的三条

1. 卡带版容量对不上：分层口径不同，不是缺文件。
2. DLC 页面有授权、进去没内容：卡带版常见形态，内容在更新层。
3. 同标题两份包：用差异比对，不要凭文件名判断。
