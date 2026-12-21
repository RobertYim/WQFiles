# 多账号切换（Multi-Profile Switching）技术方案设计

> 关联文档：需求文档 [multi-profile-switching.md](./multi-profile-switching.md) | 领域词汇表 [GLOSSARY.md](../GLOSSARY.md) | 架构决策 [ADR-0001](./adr/0001-profiles-separate-from-backups.md) & [ADR-0002](./adr/0002-move-first-profile-switching.md)

---

## 1. 总体架构与模块划分

遵循项目现有 `WQApps` / `WQAppsSupport` 的分层模式（UI 与 I/O 编排在 `.m`，纯逻辑与校验在 `.h` 以便 macOS 单元测试），新增以下模块：

| 模块文件 | 职责 | 复用现有能力 |
|---|---|---|
| `WQProfilesSupport.h` | 纯 Foundation/POSIX 无副作用逻辑：Profile 清单校验、Journal 状态机、`profileID` 合法性校验、无锁 SQLite `-wal` 集合拦截策略 (`WQProfilesSQLiteMemberBlocksSwitch`) | 复用 `WQAppsSupport.h` 中的 `WQAppsSupportBundleIDValid`、`WQAppsSupportIsGroupID`、`WQAppsSupportGroupRelation`、`kWQContainerMetadataName` |
| `WQProfilesAdapter.h` / `WQProfilesAdapter.m` | 薄适配层（Branch by Abstraction）：收敛对上游 `WQAccess`、`WQAccessSafety`、`WQLaunchServices`、`WQLocalization`、`WQUI` 的全部调用；通过独立 `WQProfiles.strings` 表本地化并回退到 `en.lproj/WQProfiles.strings` | 复用 `WQOpenDirectoryNoLinks`（含 iOS 15 单次 `open` + `F_GETPATH` 回退）、`wq_write_data_durably`（`F_FULLFSYNC` 原子落盘）、`wq_sqlite_family_refusal`（仅拦截活跃锁，放行无锁 `-wal` 集合） |
| `WQProfiles.h` / `WQProfiles.m` | Profile 生命周期管理、启动时中断恢复 `wq_recover_interrupted_profile_switch()`、独立 `Profiles` Tab UI (`WQProfilesViewController`) | 仅依赖 `WQProfilesAdapter.h` 与 `WQProfilesSupport.h`，不直接耦合上游实现细节 |
| `WQWindows.h` / `WQWindows.m` & `main.m` | 最小接缝：将 `Profiles` 追加为末尾 Tab（`index = 4`, `screen = "profiles"`），保持上游 `0..3` 窗口索引与历史存档兼容；启动时在 `wq_io()` 上调用 `wq_recover_interrupted_profile_switch()` | 挂入 `wq_window_tab_*` / `wq_window_entry` / `wq_window_screen` / `wq_window_entry_title` 注册表，与 `wq_recover_interrupted_restore()` 同阶段执行 |
| `en.lproj/WQProfiles.strings` / `zh-Hans.lproj/WQProfiles.strings` | 独立 strings 表（不改动上游 44 份 `Localizable.strings`），其余 42 种语言自动回退到英文表 | `tests/test_localization.py` 与 `tests/test_profiles_localization.py` 各自独立通过 |

---

## 2. 存储结构与元数据格式

### 2.1 目录布局（位于 `Documents/Profiles/`）

```text
Documents/Profiles/
├── .switch-journal.plist              # 全局切换事务日志（单次仅允许一个活跃事务）
└── <bundleID>/
    ├── manifest.plist                 # Managed App 元数据与 Active Profile 指针
    ├── .staging/                      # 事务中转暂存目录（仅切换过程中存在）
    └── <profileID>/                   # Inactive Profile 归档目录（UUID 或安全 slug）
        ├── Documents/
        ├── Library/                   # 含 Library/Caches
        └── Groups/
            └── <groupID>/             # 每个 Bound App Group 对应一个子目录
```

### 2.2 `manifest.plist` 结构

```xml
<dict>
  <key>Format</key> <integer>1</integer>
  <key>BundleID</key> <string>com.example.app</string>
  <key>ActiveProfileID</key> <string>prof_a</string>
  <key>BoundGroupIDs</key>
  <array>
    <string>group.com.example.app</string>
  </array>
  <key>Profiles</key>
  <array>
    <dict>
      <key>ProfileID</key> <string>prof_a</string>
      <key>Name</key> <string>账号 A</string>
      <key>CreatedAt</key> <date>...</date>
      <key>LastActivatedAt</key> <date>...</date>
    </dict>
  </array>
</dict>
```

> **设计约束**：`manifest.plist` 与 `.switch-journal.plist` 经 `WQProfilesAdapter` 复用上游 `wq_write_data_durably()`（临时文件 + `F_FULLFSYNC` + 原子重命名 + 父目录 `fsync`），防止写入一半掉电损坏元数据。

---

## 3. 核心切换引擎与事务状态机

> **已知限制（后续演进）**：当前 `wq_tree_is_quiescent` 仅检查 `Documents`、`Library` 及各 App Group 根目录的直接子项锁状态；嵌套子目录（如 `Library/Application Support/`）中的 SQLite 活跃锁尚未递归扫描。

### 3.1 为什么需要 Move/Clone + 事务日志（WAL 思想）

在 `WQAccess.m` 中，项目已经实现了 `fclonefileat`（APFS Copy-on-Write）与 `renameatx_np(..., RENAME_EXCL)`。由于目标 App 容器与 `Documents/Profiles/` 同处于 iOS `/var/mobile` APFS 卷上，**Move（`renameatx_np`）或 APFS CoW Clone（`fclonefileat`）** 可以避免几 GB App 每次切换都产生双倍物理空间占用与长时间拷贝。

需要注意 `worse_query` 沙盒边界：如果实测发现某些 iOS 版本禁止跨容器根目录直接 `renameatx_np`，则按以下优先级降级：
1. **Tier 1（首选）**：跨容器 `renameatx_np`（零拷贝、零额外空间）。
2. **Tier 2（降级）**：目录树内逐文件 `fclonefileat`（APFS CoW 共享数据块，几乎不占额外空间）→ 校验完成后删除源目录。
3. **Tier 3（兜底）**：仅当卷不支持 clone 时走流式拷贝 + 空间检查（复用 `WQAccess.m:807` 的 `fstatfs` 可用空间校验）。

### 3.2 写入静默期校验（Write Quiescence Check）

在任何会修改容器的动作（**新建空白 Profile**、**切换 Profile**）开始前，必须串行执行：
1. 调用 `wq_grant()` 确保拥有目标 App 容器及所有 **Bound App Groups** 容器的访问权。
2. 对目标 App 容器的 `Documents`、`Library` 及 **Bound App Groups** 执行写入静默检测：
   * 复用 `WQApps.m` 的多次采样对比（mtime / size / inode 稳定性）与 `WQAccess.m` 的 SQLite 伴随文件检查（`-wal` / `-shm` / `-journal`）。
   * **若检测到仍在写入或锁文件活跃**：立即中止操作，弹窗提示用户「请先在多任务切换器中彻底划掉目标 App 后重试」，**不提供强行继续**。

### 3.3 切换事务状态机（`.switch-journal.plist`）

切换（`fromProfileID` → `toProfileID`）或新建空白 Profile（`toProfileID` 为空容器）严格按以下状态推进，每一步落盘更新 `Phase`：

1. **`Phase = "Preparing"`**：
   * 记录 `Format = 1`、`BundleID`、`FromProfileID`、`ToProfileID`、`BoundGroupIDs`、`ContainerPath`、`ContainerDevice` (`st_dev`)、`ContainerInode` (`st_ino`)、各 Group 容器的 `(st_dev, st_ino)`。
   * 校验 `ToProfileID` 归档目录完整性（若是切换），缺失则直接中止并删除日志。
2. **`Phase = "ArchivingCurrent"`**：
   * 清空目标 App 容器的 `tmp/`。
   * 将当前容器的 `Documents`、`Library`（含 `Caches`）及 **Bound App Groups** 内容移入 `Documents/Profiles/<bundleID>/.staging/out/`（或直接移入 `<fromProfileID>/` 临时目录）。
   * 移出完成后，将 `<fromProfileID>` 原子就位。
3. **`Phase = "ActivatingTarget"`**：
   * 清空目标 App 容器及 **Bound App Groups** 中的残留项（如 `tmp/`）。
   * 若为**切换**：将 `<toProfileID>/` 中的 `Documents`、`Library` 及 `Groups/<groupID>` 移入对应目标容器。
   * 若为**新建空白 Profile**：保持目标容器 `Documents`、`Library` 为空目录状态（以及 Bound App Groups 为空）。
4. **`Phase = "Committed"`**：
   * 原子更新 `manifest.plist` 的 `ActiveProfileID = toProfileID` 与 `LastActivatedAt`。
   * 将 journal 标记为 `Committed` 后删除 `.switch-journal.plist` 与 `.staging/`。

### 3.4 启动时中断恢复（`wq_recover_interrupted_profile_switch`）

参考 `WQApps.m:2821` 的 `wq_recover_interrupted_restore()`，在 App 启动后的 `wq_io()` 队列中执行幂等恢复：
* **无日志或 `Phase == "Committed"`**：清理残留 `.staging/` 与日志，正常启动。
* **`Phase == "Preparing"`**：尚未修改目标容器，直接清理 `.staging/` 与日志。
* **`Phase == "ArchivingCurrent"`**：目标容器可能只移出了一半。先校验 `(ContainerDevice, ContainerInode)` 确认 App 未被卸载重装；若容器仍在，将 `.staging/out/` 中已移出的部分**回滚**回原容器，保持 `ActiveProfileID` 不变。
* **`Phase == "ActivatingTarget"`**：`<fromProfileID>` 已完整归档，目标容器处于半写入状态。清空目标容器后，可选择**继续完成激活 `<toProfileID>`** 并更新 `manifest.plist`，或回滚恢复 `<fromProfileID>`，确保不出现两个账号文件混杂的“缝合态”。
* **容器已被外部卸载/重装（`ENOENT` 或 `st_dev/st_ino` 变化）**：停止操作容器，保留已归档数据，关闭日志并提示用户。

---

## 4. UI 与交互设计（独立 `Profiles` Tab）

### 4.1 Tab Bar 与多窗口集成（`WQWindows` & `main.m`）
* 追加为每个窗口的末尾 Tab（**不移动上游 `0..3` 索引**，保证 `0.9.80` 既有 `WQWindows` 存档与 `openToolCard:` 零冲突兼容）：
  * 索引：`4`（`WQWindowTabCount = 5`）
  * 标题：`WQProfilesLocalized(@"Profiles")`
  * 图标：`person.2.crop.square.stack`（SF Symbols）
  * 屏幕标识：`@"profiles"`
  * 控制器：`WQProfilesViewController`（由 `wq_window_tab_root` / `wq_window_screen` 构造）

### 4.2 页面层级
1. **`WQProfilesViewController`（Managed Apps 列表）**：
   * 展示所有已纳管的 App（图标、名称、当前 `ActiveProfile` 徽标、Profile 总数）。
   * 右上角 `+` 按钮：弹出已安装 App 选择器（复用 `WQLaunchServices` 数据源，过滤掉已纳管 App）。
   * 点击某个 Managed App 进入 `WQAppProfilesViewController`。
2. **首次纳管引导（Onboarding Sheet / Alert Flow）**：
   * Step 1：**Keychain 限制提示弹窗**（明确说明“仅切换本地容器与 App Group 数据，不含系统 Keychain”）。
   * Step 2：**Bound App Groups 确认列表**（默认勾选 `WQAppsSupportGroupRelation >= 1` 的 Group，允许用户增删）。
   * Step 3：**命名当前 Active Profile**（默认填充“账号 1”或“Main”，确认后写入 `manifest.plist`）。
3. **`WQAppProfilesViewController`（单 App Profile 管理与切换）**：
   * Section 1：**Active Profile**（高亮显示当前生效档案，支持重命名，**禁用删除**）。
   * Section 2：**Other Profiles**（点击某行即触发切换流程；左滑支持重命名、删除并二次确认）。
   * Section 3：**操作与配置**：
     * 「新建空白 Profile…」
     * 「Bound App Groups（已绑定 N 个）」→ 进入 Group 勾选页，变更时提示对已有 Inactive Profile 的影响。

---

## 5. 测试与验证计划

1. **macOS 宿主单元测试（`tests/`）**：
   * `tests/WQProfilesSupportTests.m`：特征测试覆盖 `manifest.plist` 校验、Profile 重名/非法名称拦截、禁止删除 Active Profile、Journal 各 `Phase` 与异常字段恢复决策矩阵，以及真实临时 SQLite `-wal` 集合（无锁放行、与上游 `wq_sqlite_family_pending_refusal` 语义差异、活跃锁与 `-shm` 锁拦截）。
   * `tests/WQWindowsTests.m`：验证末尾 `Profiles` Tab（索引 `4`）与 `0.9.80` 旧三元素 `tabs` 存档向后兼容。
   * `tests/test_localization.py` & `tests/test_profiles_localization.py`：验证上游 44 份表未受影响，独立 `WQProfiles.strings` 键集合、占位符与代码引用完整一致。
2. **真机与 CI 验证（`MINIMUM_IOS_VERSION=15.0`）**：
   * CI（`.github/workflows/build.yml`）执行上述宿主测试并以 `build.sh` 编译、签名、校验 `WQFiles.ipa`。
   * 实测 `renameatx_np` 跨容器移动 vs `fclonefileat` 的权限表现，确认 Tier 1 / Tier 2 实际可用路径。
   * 实测带 Bound App Groups 的 App 切换前后数据隔离与一致性。
   * 实测目标 App 在后台运行时触发写入拦截提示，划掉 App 后可正常完成切换。
