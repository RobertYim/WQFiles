# 多账号切换（Multi-Profile Switching）需求文档

> 相关文档：领域术语定义见 [GLOSSARY.md](../GLOSSARY.md)，核心架构决策见 [ADR-0001](./adr/0001-profiles-separate-from-backups.md) 与 [ADR-0002](./adr/0002-move-first-profile-switching.md)。

## 1. 背景与目标

部分 iOS App 本身不支持多账号登录，或频繁切换账号操作繁琐。WQFiles 已经通过 `worse_query` 具备读写其他 App 数据容器及 `App Group` 容器的能力，本需求旨在现有 **Backup**（一次性快照备份/恢复）之外，新增独立的 **Profile**（多账号档案）管理与一键切换能力，让用户可以在同一台设备上为单个 App 维护多个本地账号数据并在它们之间快速、安全地来回切换。

---

## 2. 范围定义（MVP）

### 2.1 本期包含（In Scope）
* 在底部导航栏新增独立的 **Profiles** Tab，集中展示与管理所有 **Managed App**（已纳管多账号的 App）。
* 在 **Profiles** Tab 中通过 `+`（添加 App）选择已安装 App 并启用多账号管理（成为 **Managed App**）。
* 首次启用时，将当前容器数据直接纳管为第一个 **Profile**（即 **Active Profile**）。
* 新建空白 **Profile**（自动归档当前 **Active Profile** 并清空容器，供用户登录新账号）。
* 在多个 **Profile** 之间双向切换（切换前自动保存当前 **Active Profile** 最新数据，再切入目标 **Profile**）。
* **Bound App Groups** 管理：自动推荐关联的 `group.*` 容器（复用 `WQAppsSupportGroupRelation`），并支持用户手动勾选调整，随 **Profile** 同步切换。
* **Profile** 重命名与删除（禁止删除当前 **Active Profile**）。
* 切换前写入冲突检测与拦截（检测到目标 App 仍在写入时拦截操作，提示用户先划掉目标 App）。
* 切换中断恢复机制（防止切换中途闪退或被系统杀后台导致数据丢失）。
* 首次启用时的 Keychain 局限性明确提示。

### 2.2 本期不包含（Out of Scope / Non-Goals）
* **Profile** 的 ZIP 打包分享、导出与外部导入（继续由现有 `AppBackups` / **Backup** 承担）。
* iOS 快捷指令（Shortcuts）自动化集成。
* 独立的全局 **Profiles** Tab 已纳入本期范围；`Apps` Tab 的弹窗菜单保持精简，不堆叠多个 Profile 选项。
* 系统 Keychain 数据的读取、备份或切换（受限于 `worse_query` 沙盒边界）。

---

## 3. 核心概念与数据模型

### 3.1 领域关系
* 一个 **Managed App**（以 `bundleID` 标识）拥有 1 个 **Active Profile** 和 0 到多个 **Inactive Profile**。
* 每个 **Profile** 包含：
  * 元数据：`profileID`（唯一标识）、`name`（用户可编辑名称）、创建时间、最近激活时间。
  * App 容器数据：`Documents` 与 `Library`（**包含 `Library/Caches`**；**不包含 `tmp`**）。
  * **Bound App Groups** 数据：该 App 当前绑定的一组 `group.*` 容器内容（除系统容器元数据文件外）。

### 3.2 存储位置与目录结构
* **Profile** 数据存放于 WQFiles 的 `Documents/Profiles/` 下（与 `AppBackups` 同级，在系统“文件”App 中可见）：
  * 例如：`Documents/Profiles/<bundleID>/manifest.plist`（记录 `activeProfileID`、绑定 `boundGroupIDs`、各 Profile 元数据）。
  * 每个 **Inactive Profile** 的归档目录：`Documents/Profiles/<bundleID>/<profileID>/`
    * `Documents/`
    * `Library/`
    * `Groups/<groupID>/`（每个绑定的 App Group 对应一个子目录）
* **Active Profile** 的实时数据位于系统原生的 App 容器与 App Group 容器中；其 `Documents/Profiles/<bundleID>/<activeProfileID>/` 下在激活期间不保留重复全量副本（或仅作事务中转使用）。

---

## 4. 功能流程与交互需求

### 4.1 入口（独立 Profiles Tab）
* 在底部 Tab Bar（与 `Home`、`Apps`、`Cache Cleaner`、`Backups` 并列）新增独立的 **Profiles** Tab，避免在 **Apps 列表**的弹出菜单（Action Sheet）中堆叠过长选项。
* **Profiles Tab 首页**：
  * 展示所有 **Managed App**，每行显示 App 图标/名称及当前 **Active Profile** 标识。
  * 点击某个 **Managed App** 进入该 App 的 Profile 管理与切换页（展示全部 **Profile** 列表、一键切换、新建空白 Profile、重命名、删除及调整 **Bound App Groups**）。
  * 右上角提供 `+` 按钮（添加 App），点击后从已安装 App 列表中选择目标 App 进入首次启用流程。

### 4.2 首次启用与纳管
1. 用户为尚未纳管的 App 选择启用 Profile。
2. 弹窗提示 **Keychain 限制说明**：明确告知“仅切换本地容器与 App Group 数据，不包含系统 Keychain；强依赖 Keychain 保存登录态的 App 切换后可能仍保持原账号或需要重新登录”。
3. 展示系统通过 `WQAppsSupportGroupRelation` 自动推荐的关联 App Groups，允许用户手动勾选确认 **Bound App Groups**。
4. 引导用户为当前容器中的数据命名（如默认“账号 1”或自定义名称），将其纳管为第一个 **Profile** 并设为 **Active Profile**。
   * *注：首次纳管只需写入元数据，无需移动或复制当前容器中的已有文件。*

### 4.3 新建空白 Profile（用于登录新账号）
1. 用户点击「新建空白 Profile」并输入新名称（如“账号 2”）。
2. 执行前置校验：
   * 检测目标 App 及 **Bound App Groups** 是否正在被写入（参考现有 `WQApps` 写入一致性检查）。
   * **若检测到正在写入**：立即中止并弹窗提示用户「请先在多任务切换器中彻底划掉（关闭）目标 App 后重试」，**不提供强行继续选项**。
3. 校验通过后，写入事务日志（Journal），按顺序执行：
   * 清空目标 App 容器的 `tmp`。
   * 将当前 **Active Profile** 的 `Documents`、`Library`（含 `Caches`）及 **Bound App Groups** 数据移出/归档到其 `Documents/Profiles/<bundleID>/<oldProfileID>/`。
   * 清空目标 App 容器（`Documents`、`Library`、`tmp`）及 **Bound App Groups** 容器内容。
   * 创建新 **Profile** 记录，并将 `activeProfileID` 更新为新 `profileID`。
   * 标记事务完成。
4. 提示用户：新 Profile 已就绪，现在可以打开目标 App 登录新账号。

### 4.4 一键切换 Profile
1. 用户在 Profile 列表中点击某个 **Inactive Profile**（目标 Profile）。
2. 执行前置校验：
   * 检查目标 Profile 目录结构及关键数据是否存在（防止用户在“文件”App 中误删）。若缺失则中止并报错提示。
   * 检测目标 App 及 **Bound App Groups** 是否正在写入；**若正在写入，拦截并提示先划掉目标 App**。
3. 校验通过后，写入事务日志（Journal），按顺序执行：
   * 清空目标 App 容器的 `tmp`。
   * 将当前 **Active Profile** 的数据（`Documents`、`Library` 含 `Caches`、**Bound App Groups**）移出归档到 `<oldProfileID>` 目录。
   * 将目标 **Profile**（`<newProfileID>`）的数据移入目标 App 容器及对应的 **Bound App Groups** 容器。
   * 更新 `activeProfileID` 为 `<newProfileID>`，刷新最近激活时间，清理/标记事务完成。
4. 提示切换成功。

### 4.5 重命名与删除 Profile
* **重命名**：任意 **Profile**（含 **Active Profile**）均支持修改显示名称（不可与同一 App 下其他 Profile 重名，不可为空）。
* **删除**：
  * **禁止删除当前 Active Profile**（UI 上禁用删除按钮或点击时提示“无法删除当前正在使用的 Profile，请先切换到其他 Profile”），防止误删正在使用的线上数据。
  * **Inactive Profile** 支持删除，删除前需二次确认，确认后移除对应归档目录及元数据记录。

### 4.6 调整 Bound App Groups
* 允许用户在 App 的 Profile 管理页查看和调整 **Bound App Groups** 列表。
* 若在已有多个 Profile 后新增或移除绑定 Group，需明确提示用户当前变更对已有 **Inactive Profile** 的影响（例如：新增绑定的 Group 仅在后续切出时开始随当前 Active Profile 归档，历史 Inactive Profile 中不包含该 Group 的旧数据）。

---

## 5. 非功能与安全性要求

### 5.1 文件操作策略（空间与速度优先）
* 移出与移入优先采用同卷 `rename`（Move）或 APFS `clonefile` + 原子替换，以减少双倍存储空间占用并提升大体积 App（数 GB）的切换速度。
* 需在实现阶段验证 `worse_query` 权限下跨容器 `rename` 的系统行为；若受限于容器边界无法直接跨容器 `rename`，则采用 APFS `clonefile` 或安全中转移动并清理源目录，同时保持以下事务一致性保证。

### 5.2 中断恢复（Crash Recovery）
* 每次切换或新建空白 Profile 前，在本地持久化事务日志（记录 `phase`、`fromProfileID`、`toProfileID`、`bundleID`、涉及的 `boundGroupIDs` 与临时中转路径）。
* 若 WQFiles 在切换途中闪退或被系统杀掉，下次启动时（参考现有 `wq_recover_interrupted_restore` 机制）自动检测未完成的 Profile 事务，根据日志所处阶段安全回滚或完成状态修复，确保 **Active Profile** 与 **Inactive Profile** 数据不丢失、不混杂。

### 5.3 边界场景处理
* **目标 App 被外部卸载或重装**：切换前若发现目标 App 容器或某 **Bound App Group** 容器不存在，需中止操作并提示用户检查 App 安装状态。
* **用户在“文件”App 误删归档目录**：切换前校验目标 **Inactive Profile** 归档目录完整性，缺失时明确报错并阻止清空当前 **Active Profile**。
* **磁盘空间不足**：若采用 `clonefile` 或降级复制，操作前检查可用空间，避免写到一半空间耗尽。
