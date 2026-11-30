# Patched hactool (third_party/hactool)

上游：[hactool](https://github.com/SciresM/hactool)（SciresM），随包内 `LICENSE` 一同分发。
这里放的是**我们打过补丁的源码**，用来重新生成 `tools/hactool/hactool`（app 内的
`Contents/Resources/bin/hactool`）。重新编译：

```
./scripts/build-hactool.sh          # 或 --clean 全量重来
```

`mbedtls/` 只保留了 `include/` 与 `library/`（去掉 tests/ programs/ doxygen/ 等），
因为 Makefile 只需要这两处。

## 我们的改动

| 文件 | 改动 | 为什么 |
|---|---|---|
| `settings.h`, `nca.h`, `nca.c` | NCA 分区上下文增加 `base_offset`，CTR 分支 seek 时补上 | 某个 15.5 GB 的重打包 NSP 里 NCA 不在文件 0 偏移，原版把分区偏移当成绝对偏移，导致解密错位、哈希全 FAIL |
| `nsp.c`（新增） | `-t nsp`：遍历 PFS0 → 逐个 NCA 原地验签名/哈希，并从包内 `.tik` 自动登记标题密钥 | 原版 `-t pfs0` 只会列文件，深检永远拿不到结论（这就是“44 项全部无法验证”的根因） |
| `nsp.c` | 打印 `NSP_NCA_BEGIN:` / `NSP_NCA_END:` / `NSP_TICKET_PERSONALIZED` / `NSP_KEYSTATE` / `NSP_NCA_RETRY` / `NSP_RESULT` 标记 | Swift 侧靠这些标记做逐 NCA 结论，不再“某行说 fail 就整包红” |
| `nsp.c` | ticket 密钥代回退：哈希 FAIL 且 NCA 头 `crypto_type` ≠ ticket 代次时，按 NCA 头的代次重新解密钥再验一次；**不设 NCA 尺寸上限**（重试只在内存内重解密校验，不写大文件） | 重打包工具常把内容用某一代 titlekek 包出来却在 ticket 里写另一代（某 DLC：ticket 13、内容实际 12）。早先的 8GB 上限会把 某个 11 GB 的本体跳过重试、误判红；去掉后大包也能换代次纠正 |
| `xci.c` | 新增 `xci_walk_partition_ncas()`：遍历 secure 分区 HFS0 条目，逐个构造 `nca_ctx_t`（带完整 `tool_ctx`、`base_offset`、`file_size`）走 `nca_process`，并打印 `NSP_NCA_BEGIN/END` 标记 | 原版 `-t xci` 只验卡片头，深检拿不到 NCA 级结论；XCI 内 NCA 是 Standard crypto、不需要 titlekey，与 NSP 复用同一条 NCA 验签/哈希通路后，无 ticket XCI 也能逐 NCA 出签名/哈希结论 |
| `extkeys.c`, `extkeys.h` | 新增 `settings_replace_decrypted_titlekey()` | 上面那次重试需要覆盖已登记的密钥（原 `settings_add_decrypted_titlekey` 遇到已存在会直接返回） |
| `main.c`, `Makefile` | 注册新 `-t nsp` 处理器 | 同上 |
| `nca.c`, `nca.h` | BKTR 布局校验从"必须首尾严格相接"改成"只要不越界/不重叠"：两张表允许 0x4000 对齐留 padding；`bktr_section_ctx_t` 新增 `subsection_end`，结尾哨兵用表尾而不是 section 尾 | 新版累积更新（cumulative update）的补丁 NCA 会留 padding，原判断直接判 `Invalid BKTR layout!` 并把整个补丁分区跳过，导致哈希全 FAIL（上游 issue #134） |
| `nca.c` | `subsection_block->total_size` 与表偏移不等时只告警，仍继续解析；只有 total_size 越过表起点才判畸形 | 同上，累积更新的虚拟尺寸与物理表位置本来就不一定相等 |
| `nca.c` | RomFS / BKTR 分区在层级之后多打一行 `Data Layer (Level 5) (GOOD/FAIL): 数据本体校验` | 把"数据本体完整性"和"哈希树自身一致性"分开看，避免把上层哈希表不一致误报成数据损坏 |
| `xci.c` | 新增 `xci_register_partition_tickets()`，遍历 secure 分区里的 `.tik` 并调用共享的 `register_ticket_key()`；`nsp.c` 里该函数去掉 `static`，原型放进 `nsp.h` | 重打包 XCI 把 `.tik/.cert` 一起塞进 secure 分区，但 XCI 走的是 NCA 通道、不做 ticket 登记，Titlekey crypto 的 NCA（含更新补丁）只会报 `Titlekey: Unknown`，哈希全 FAIL。登记后与 NSP 路径行为一致 |

| `settings.h`, `nca.c`, `main.c` | 新增 `--titlekey-plain=KEY`：直接把已解开的 titlekey 交给 NCA 解密，跳过 titlekek 再解一次 | 单独验某个 Rights-ID NCA 时，NCA 头里的 `crypto_type` 常和 ticket 的 keygen 不同，用 `--titlekey` 会被按 NCA 头代次再解一遍，结果全 FAIL |
| `xci.c`, `nsp.c` | 环境变量 `HACTOOL_DUMP_GEOM=1` 打印每个 NCA 的绝对偏移与长度；`HACTOOL_DUMP_TK=1` 打印从 ticket 解出的 rights id 与明文 titlekey | 深度校验要按绝对偏移把基版/补丁 NCA 抽出来单独跑 `--basenca`，靠日志坐标比再猜结构可靠 |


## 已知限制：补丁 NCA（Titlekey crypto）无法离线验证

对三份重打包 XCI 实测：

- 基版 NCA（Gamecard，key_area crypto）单抽出来 `-t nca -y` 全 GOOD，含 Data Layer；
- 补丁 NCA（Download，Titlekey crypto）的 section 0 用镜像内 `.tik` 解出的 titlekey 解不出 `PFS0`
  （ticket 偏移已核对：0x000 签名类型、0x180 密文 titlekey、0x285 keygen、0x2A0 rights id；
  枚举 titlekek 代次 + 加解密两个方向 + 多种 CTR 初值/偏移组合，均无命中）。
- 结论：这类重打包镜像的补丁区在离线环境下**只能判"解不开"，不能判"坏"**；`--basenca` 只有在拿到
  与内容配套的 ticket（主机上已安装更新对应的票）时才有意义。工具侧已把这条路径做到"能走到哪一步
  就停在哪一步"，不再把缺票导致的哈希 FAIL 计入数据损坏。

## 谁在用这个二进制

- 标准构建的 postBuild 脚本把 `tools/hactool/hactool` 拷进 app 的 `Resources/bin/`。
- `scripts/test-inspector.sh` 用它跑回归。
- app 的「深度检查」通过 `DeepVerifier` 调它（`--verify`）。

改这里的源码后务必跑一次 `./scripts/build-hactool.sh` 并 `./scripts/test-inspector.sh`，
否则 app 里躺的还是旧二进制。

## 2026-11-30 更正：补丁 NCA（Titlekey crypto）现在可以离线解开

上节"无法离线验证"的结论作废。某更新 NCA（Rights ID 已隐去）实测：

- 镜像内对应 ticket 的密文 titlekey 在 `0x180`，共 16 字节；
- 用 `prod.keys` 里的 `titlekek_10`（取 NCA 头 `Master Key Revision = 0x10`）做 AES-128-ECB 解密，
  得到明文 titlekey（此处不记录具体值）；
- 传给 `--titlekey-plain=<明文 key>` 后，BKTR 超级块、重定位表（25 桶）与分段表（6 桶）全部正常解析，
  `--basefake --listromfs` 也能列出更新层的文件树。

之所以之前一直失败，是因为 `prod.keys` 的键名后面带空格（`titlekek_10 = xxx`），
按 `split('=')` 不 strip 就会取到带尾随空格的键名，查表永远落空。

新增补丁：

| 文件 | 改动 | 原因 |
|---|---|---|
| `nca.c` | 环境变量 `BKTR_RAW_DIR=<dir>` 导出解密后的 `relocs.bin` / `subs.bin` | 覆盖率审计（本体被裁掉的尾部是否全落在 patch 段内）必须在电脑侧对表做区间运算，仅靠屏幕输出的汇总数字不够 |
| `config.mk`/mbedtls | 本机 mbedtls 改为 arm64 重编 | 原 universal 二进制里的 mbedtls 是 x86_64 切片，增量编译链接必失败 |

> 注意：`BKTR_RAW_DIR` 导出的表布局尚未完全校准。已确认：重定位块头 `{u32,u32 num_buckets,u64 total_size}`、
> `bucket_virtual_offsets` 起点 0x10、桶起点 0x4000（`offsetof` 实得 0x4000，0xD8..0x4000 为 0 填充）、
> 单条 entry 20 字节（`u64 virt,u64 phys,u32 is_patch`）。但桶与桶之间的步进到底是
> 固定 `sizeof(bucket)+sizeof(entry)` 还是按 `num_entries` 变长打包，与文件实测对不上，
> 需再做一次校准才能拿它算覆盖率。
