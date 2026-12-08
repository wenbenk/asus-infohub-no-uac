# ASUS_InfoHub 开机 UAC 修复工具

让 **ASUS_InfoHub**（华硕 PRIME / ROG 一体式水冷的 LCD 控制台）在开机时自动启动，
但**不再弹出 UAC 提权窗口**。

> 适用于 Windows 10 / 11，PowerShell 5.1 及以上。全程中文交互，一条命令完成，可一键还原。

---

## 问题是什么

`ASUS_InfoHub.exe` 的程序清单里写死了 `requireAdministrator`，也就是它**必须**以管理员
身份运行；而华硕把它注册成了普通的注册表自启项：

```
HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Run
HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run
```

Windows 无法为 Run 键启动的进程静默提权，所以每次登录都必须弹一次 UAC。

## 怎么修

把“Run 键自启”换成“**计划任务 + 最高权限**”自启：

1. 删除两处 Run 键启动项（先备份）；
2. 创建一个计划任务：**登录时触发**、**使用最高权限运行**、延迟 15 秒启动。

计划任务在创建时就由管理员授权，之后每次登录系统直接用完整令牌启动它，**不再弹 UAC**。
这是微软官方支持的做法，比关闭 UAC（`EnableLUA=0`）安全得多——那个做法会让所有程序都无提示提权。

## 使用方法

1. 下载本仓库（`Code` → `Download ZIP`），解压到任意目录；
2. 双击 **`Fix-ASUS-InfoHub-UAC.cmd`**；
3. 在弹出的 UAC 窗口点“是”（**只需这一次**）；
4. 在菜单里输入 `1` 回车。

```
==================================================================
  ASUS_InfoHub  开机 UAC 修复工具   v2.0.0
==================================================================

【环境】
  Windows       Windows 11 Pro 24H2 (build 26100.2314)
  用户          DESKTOP-XXXX\YourName
  程序          C:\Program Files (x86)\ASUS_InfoHub\ASUS_InfoHub.exe
  运行中        否

【当前配置】
  启动项        2 处（当前用户 + 所有用户 (32 位)）
  计划任务      未创建

【结论】
  状态          开机时会弹 UAC
  这就是你现在遇到的问题；执行 [1] 即可修复。

------------------------------------------------------------------
  请选择操作：

    [1]  修复：保留开机自启，改为静默提权（推荐）
    [2]  取消开机自启（需要时手动打开程序）
    [3]  还原为华硕原始配置
    [4]  立即测试启动（验证是否还弹 UAC）
    [5]  刷新状态
    [0]  退出
------------------------------------------------------------------
```

## 菜单说明

| 选项 | 作用 |
| --- | --- |
| `1` 修复 | 备份并删除 Run 键启动项，创建“最高权限 + 登录触发”的计划任务 |
| `2` 取消自启 | 删除启动项与计划任务（备份保留），需要时手动打开程序 |
| `3` 还原 | 删除计划任务，把备份的 Run 键启动项写回去（UAC 会重新出现） |
| `4` 测试 | `schtasks /run` 立即通过任务启动一次，验证不再弹 UAC |
| `5` 刷新 | 重新读取当前状态 |

## 命令行参数（可选）

不想用菜单时，可以直接调用 PowerShell 脚本：

```powershell
powershell -ExecutionPolicy Bypass -File .\Fix-ASUS_InfoHub-NoUAC.ps1 -Mode Status
```

| 参数 | 说明 |
| --- | --- |
| `-Mode Interactive` | 默认，显示菜单 |
| `-Mode Task` | 直接修复（不再询问） |
| `-Mode Disable` | 直接取消自启 |
| `-Mode Revert` | 直接还原 |
| `-Mode Status` | 只显示状态，不改动任何东西 |
| `-Mode Test` | 通过计划任务启动一次 |
| `-DelaySeconds <秒>` | 登录后延迟启动秒数，默认 `15` |
| `-StartNow` | 创建任务后立即启动一次 |
| `-DryRun` | 只预览将要执行的操作，**不改动系统** |
| `-NoPause` | 结束时不等回车（供其他脚本调用） |

## 备份与还原

所有痕迹都集中在一个目录：

```
C:\ProgramData\ASUS_InfoHub_NoUAC\
├── run-backup.json   原始 Run 键启动项备份
├── task.xml          创建的计划任务定义
└── fix.log           操作日志（排查问题用）
```

执行 `[3] 还原` 会删除计划任务并写回备份的启动项；也可以直接删掉计划任务
`ASUS_InfoHub_AutoStart`，再在任务管理器 → 启动 里重新打开 ASUS_InfoHub。

## 常见问题

**Q：华硕更新或重装 ASUS_InfoHub 后，UAC 又出现了？**
把程序重新加回 Run 键是华硕安装程序的常规行为。重新运行本工具选 `1` 即可。

**Q：修复后 LCD 屏幕不刷新 / 程序没启动？**
先选 `4` 测试启动；或用任务计划程序查看 `ASUS_InfoHub_AutoStart` 的“上次运行结果”。
`fix.log` 里有每一步的记录。也确认程序路径仍是
`C:\Program Files (x86)\ASUS_InfoHub\ASUS_InfoHub.exe`。

**Q：能不能干脆把 UAC 关掉？**
不建议。`EnableLUA=0` 等于对所有程序静默提权，任何恶意程序都能直接获得管理员权限。
本工具只给这一个程序开了“预授权”，其他程序照旧受 UAC 保护。

**Q：任务为什么延迟 15 秒？**
登录瞬间桌面还在加载，太早启动容易和资源管理器抢资源、托盘图标丢失。可用
`-DelaySeconds` 调整，`-DelaySeconds 0` 表示不延迟。

**Q：多用户电脑上会怎样？**
计划任务绑定当前登录的账户，只在这个账户登录时运行。其他账户如需修复，用该账户
重新运行一次本工具。

**Q：杀毒软件报毒？**
脚本只做三件事：读写 `HKCU/HKLM\...\Run`、`schtasks` 创建计划任务、读写
`C:\ProgramData\ASUS_InfoHub_NoUAC`。全部源码在这个仓库里，可自行审阅。

## 兼容性

- 适用于华硕 PRIME / ROG 系列带 LCD 的一体式水冷（ASUS_InfoHub，如 PRIME LC II 360 ARGB）
- Windows 10 / 11，x64
- Windows PowerShell 5.1 及以上（系统自带）
- 需要管理员权限（创建计划任务的必要条件）

## 目录结构

```
asus-infohub-no-uac/
├── Fix-ASUS-InfoHub-UAC.cmd         启动器：自动提权 + 运行主脚本
├── Fix-ASUS_InfoHub-NoUAC.ps1       主脚本：状态检测 / 修复 / 还原 / 测试
├── README.md
└── LICENSE
```

---

## English

**Fix the UAC prompt that appears when ASUS_InfoHub starts at logon.**

`ASUS_InfoHub.exe` is manifested as `requireAdministrator`, but ASUS registers it as a
plain `Run` key autostart — and a `Run` key entry can never be elevated silently, so
Windows shows a UAC consent dialog at every logon.

This tool removes the `Run` key entries (backing them up first) and recreates the autostart
as a **Task Scheduler task** with *Run with highest privileges* and a *logon trigger*.
The task is pre-authorized when created, so Windows starts the app elevated at logon
**without any UAC prompt**.

Run `Fix-ASUS-InfoHub-UAC.cmd`, accept the UAC prompt once, and choose `1`.
A menu (in Chinese) also offers disable / revert / test / status.

Command line: `-Mode Interactive|Task|Disable|Revert|Status|Test`, `-DelaySeconds <n>`,
`-StartNow`, `-DryRun`, `-NoPause`.

Backups and logs live in `C:\ProgramData\ASUS_InfoHub_NoUAC\`.

## License

MIT
