import Foundation

extension String {
    var l10n: String { L10n.tr(self) }
}

/// UI language selected in Settings. The app name stays "Insomnia"; only
/// user-facing copy is translated. English is the runtime default so tests
/// and a config.json without a language key keep their existing behaviour;
/// Config makes Simplified Chinese the persisted default for new installs.
enum L10n {
    nonisolated(unsafe) static var language: Config.Language = .english

    /// Translate a fixed string. Missing Chinese keys fall back to English,
    /// so every key stays readable in source and no build step is needed.
    static func tr(_ english: String) -> String {
        guard language == .chinese else { return english }
        return zh[english] ?? english
    }

    /// Translate a format string with positional `%@` or `%d` placeholders.
    /// Scans the template once so inserted arguments are never treated as
    /// templates themselves.
    static func tr(_ english: String, _ arguments: String...) -> String {
        substitute(tr(english), arguments)
    }

    private static let zh: [String: String] = [
        "Screen lock failed. Lock the screen manually.": "锁屏失败，请手动锁屏。",
        "Lid monitoring unavailable. Retrying automatically. Lock the screen manually.": "合盖监听不可用，正在自动重试。请手动锁屏。",
        "start refused: previous recovery is incomplete. Retry after recovery.": "启动被拒绝：上次恢复尚未完成，请在恢复后重试。",
        "Another session is on disk. Relaunch Insomnia to resume it.": "磁盘上有另一个会话，请重新启动 Insomnia 以恢复。",
        "Settings unavailable. Retrying automatically. Lock the screen manually.": "暂时无法读取设置，正在自动重试。请手动锁屏。",
        "Check Lock the screen in Settings. Automatic locking on lid close could not be confirmed.": "无法确认合盖自动锁屏设置。请在设置中检查“锁定屏幕”。",
        "Confirm current lock setting": "确认当前锁屏设置",
        // General settings
        "General": "通用",
        "Menu bar": "菜单栏",
        "Language": "语言",
        "English": "English",
        "简体中文": "简体中文",
        "Start or end a session with a double click": "双击开始或结束防休眠",
        "On: double-click starts the configured mode or ends it. A plain single click does nothing. Right-click opens the menu. Off: only right-click opens the menu.": "开启：双击启动或结束当前配置模式；左键单击不执行操作。右键打开菜单。关闭：只有右键打开菜单",
        "Time": "时间",
        "Run Mode": "运行模式",
        "Workday": "工作日",
        "Hours starts a session of the chosen Time. Workday keeps the Mac awake from 07:00 to the chosen hour, Monday to Friday.": "小时：按所选时间开始会话。工作日：周一至周五 07:00 至所选整点保持防休眠。",
        "Countdown": "倒计时",
        "Countdown: %@": "倒计时：%@",
        "Time left": "剩余时间",
        "End time": "结束时间",
        "What the countdown shows in the right-click menu": "倒计时在右键菜单中显示的内容",
        "Off: the eye alone shows a session, open while one runs and closed when none does. Right-click it for the time left and End session.": "关闭：仅用眼睛图标表示会话，运行时张开、未运行时闭合。右键查看剩余时间和结束会话。",
        "Keep the screen on and unlocked": "保持屏幕开启且不锁定",
        "Play a sound when you start or end a session": "开始或结束会话时播放提示音",
        "Only for a start or an end you ask for in the menu bar, and not while the displays sleep or the lid is closed.": "仅用于你从菜单发起的开始或结束；屏幕休眠或合盖时不播放。",
        "Open at login": "登录时打开",
        "Version": "版本",
        "Done": "完成",
        "Cancel": "取消",
        "Settings…": "设置…",
        "Dismiss": "忽略",
        "Quit Insomnia": "退出 Insomnia",
        "End session": "结束防休眠",
        "Start session": "开始防休眠",
        "Workday lid state unknown · retry at %@": "无法读取开合盖状态 · 将于 %@ 重试",
        "Workday start failed · retry at %@": "工作日启动失败 · 将于 %@ 重试",
        "Workday starting": "工作日会话启动中",
        "Workday waiting": "工作日等待中",
        "Workday on · next %@": "工作日已开启 · 下次 %@",
        "Workday keeps the Mac awake from 07:00 to %@, Monday to Friday": "工作日模式下，周一至周五 07:00 至 %@ 保持防休眠",
        "Start": "开始",
        "Custom": "自定义",
        "Add App": "添加应用",
        "Choose…": "选择…",
        "Remove": "移除",
        "Apps": "应用",
        "All other apps": "其他所有应用",
        "Invalid app identifier": "应用标识符无效",
        "The identifier must contain 1 to %@ bytes and no control characters.": "标识符长度须为 1 至 %@ 字节，且不能包含控制字符。",
        "App list full": "应用列表已满",
        "Reduce “%@” to fewer than %@ apps before adding another. No rules were changed.": "请先将“%@”列表中的应用数减至 %@ 个以下，再添加应用。原有规则未更改。",
        "Keep running": "保持运行",
        "Freeze when lid closes": "合盖时冻结",
        "Turn off App Nap for apps that keep running": "为保持运行的应用关闭 App Nap",
        "Keeps them at full speed in the background during a session.": "会话期间让它们在后台全速运行。",
        "Apps that keep running are never frozen or slowed down during a session. Listed apps this Mac doesn’t have are left out.": "保持运行的应用在会话期间不会被冻结或降速。此 Mac 未安装的应用不会列出。",
        "Apple apps and apps agents rely on, such as editors, terminals, browsers and meeting apps, keep running. Would freeze now: %@": "Apple 应用以及 agent 依赖的编辑器、终端、浏览器和会议应用会保持运行。现在会冻结：%@",
        "nothing else": "无其他应用",
        "Hours": "小时",
        "Minutes": "分钟",
        "Days": "天",
        "Up to %@ days": "最多 %@ 天",
        "None on this Mac": "此 Mac 上未安装",
        "%@ and %@ more": "%@ 等 %@ 个",
        "Never": "从不",

        // Menu bar style and click wording
        "Pills": "输入框",
        "Compact": "紧凑",
        "Minimal": "极简",
        "Popover": "弹窗",
        "Duration pills and the countdown beside the eye.": "眼睛图标旁显示时长输入框和倒计时。",
        "Only the eye. A click opens the pills in a panel.": "仅显示眼睛图标。单击在面板中打开时长输入框。",
        "The eye and its countdown. Any click opens a popover.": "眼睛图标和倒计时。单击打开弹窗。",

        // Lid-close section
        "When the lid closes": "合盖时",
        "Lock the screen": "锁定屏幕",
        "On: closing the lid during a session locks the screen, and opening it asks for your login password. Command-line agents and browser automation keep running; agents that work through the screen, such as computer use, wait until you sign in. Off: the Mac stays signed in with the lid closed. A lid closed on an external display does not lock until the display is unplugged.": "开启：会话期间合盖会锁定屏幕，开盖后需输入登录密码。命令行 agent 和浏览器自动化继续运行；通过屏幕操作的 agent（如 computer use）需等你登录。关闭：合盖时保持登录状态。外接显示器合盖后，拔掉显示器前不会锁定。",
        "Turn off the display and keyboard backlight": "关闭屏幕和键盘背光",
        "Mute audio": "静音",
        "On Mac laptops with Apple silicon or a T2 chip, closing the lid disconnects the built-in microphone in hardware. Recording a meeting with the lid closed needs AirPods or an external mic.": "在搭载 Apple 芯片或 T2 芯片的 Mac 笔记本上，合盖会在硬件层面断开内置麦克风。合盖录制会议需要使用 AirPods 或外接麦克风。",
        "Turn on Low Power Mode": "开启低电量模式",
        "Only the battery setting changes. The power adapter setting stays the same.": "只更改电池供电时的设置，电源适配器设置保持不变。",
        "Off by default. When on, the display never turns off on its own during a session, so the screen saver never starts and the screen never locks while idle, and agents that drive the screen keep working. With the lid closed the display goes to brightness 0 instead of sleeping. \"Lock the screen\" under When the lid closes still locks it at a lid close. When the session ends, idle display sleep and the lock come back. Anyone who opens the Mac during the session finds it unlocked, unless a lid close locked it.": "默认关闭。开启后，会话期间屏幕不会自行关闭，屏保不会启动，空闲时也不会锁屏，操作屏幕的 agent 可继续工作。合盖时屏幕亮度降为 0 而不是休眠。“合盖时”下的“锁定屏幕”仍会在合盖时锁定。会话结束后，空闲休眠和锁屏恢复。会话期间打开 Mac 的人会发现它未锁定，除非合盖已锁定。",
        "Edit Apps…": "编辑应用…",

        "Network available": "网络可用",
        "Network unavailable": "网络不可用",
        "Waiting for macOS to restore connectivity.": "正在等待 macOS 恢复网络连接。",
        "Network was down %@.": "网络中断了 %@。",

        // Battery
        "Battery": "电池",
        "Turn on Low Power Mode below": "低于以下电量时开启低电量模式",
        "End the session below": "低于以下电量时结束会话",
        "Stays below the Low Power Mode level. Moving one onto the other moves it along, and Never for Low Power Mode turns this off.": "保持低于低电量模式阈值。移动其中一个会带动另一个；低电量模式设为“从不”会关闭此项。",
        "Protect against overheating": "防止过热",
        "When the Mac runs hot, Insomnia enables Low Power Mode for battery use. Critical heat ends the session on either power source.": "Mac 发热时，Insomnia 会开启电池供电时的低电量模式。温度过高时，无论是否插电都会结束会话。",
        "Keep Low Power Mode on until the Mac fully cools": "保持低电量模式直到 Mac 完全冷却",
        "When enabled, the battery setting stays on until the thermal state returns to nominal. Otherwise it turns off below serious and may switch on again as the Mac heats up.": "启用后，电池供电时的低电量模式会保持开启直到温度恢复正常。否则，温度降至严重以下时即关闭，Mac 再次升温时可能重新开启。",

        // Menu rows and actions
        "Time left: %@": "剩余时间：%@",
        "Relaunch %@ unthrottled": "重新打开 %@ 并解除限制",
        "Stop waiting for %@": "停止等待 %@",
        "Lid: closed": "合盖：已合上",
        "Lid: open": "合盖：已打开",
        "%@% charging": "%@% 充电中",
        "Thermal: %@": "温度：%@",
        "Insomnia set Low Power Mode for battery use": "Insomnia 已开启电池供电时的低电量模式",
        "1 app frozen": "已冻结 1 个应用",
        "%d apps frozen": "已冻结 %d 个应用",
        "last gap %@s": "上次断网 %@ 秒",
        "Lid closed": "合盖",
        "Lid open": "开盖",
        "On power adapter": "已接电源",
        "Charging": "充电中",
        "Charging %@": "充电 %@",
        "%@ left": "剩余 %@",
        "%@ to full": "充满还需 %@",
        "Calculating…": "正在计算…",
        "Starting…": "正在开始…",
        "Session starting": "会话启动中",
        "Recovery pending": "等待恢复系统设置",
        "Could not launch the system command.": "无法启动系统命令。",
        "Power command failed (status %d).": "电源管理命令失败（状态码 %d）。",
        "Check power permissions with scripts/install.sh.": "请使用 scripts/install.sh 检查电源管理权限。",
        "Retry recovery": "重试恢复",
        "Sleep restoration awaiting verification": "正在等待确认休眠已恢复",
        "Ending…": "正在结束…",
        "Couldn’t start": "无法开始",
        "Hold to end the session": "长按结束防休眠",
        "Press and hold": "按住不放",
        "Shown": "已显示",
        "Hidden": "已隐藏",
        "Type a time in days, hours and minutes": "输入天、小时和分钟",
        "Quit and relaunch": "退出并重新打开",
        "Error": "错误",

        // Prompts and notices
        "Quit and relaunch %@?": "退出并重新打开 %@？",
        "Insomnia quits %@ and opens it again with the two flags that stop it throttling hidden windows. Your windows and tabs come back only if %@ is set to reopen them on startup. If %@ has not quit after %d s, nothing is relaunched.": "Insomnia 会退出 %@，然后用阻止其限制隐藏窗口的两个参数重新打开。只有 %@ 设置为启动时恢复窗口和标签页，它们才会恢复。如果 %@ 在 %d 秒内未退出，则不会重新打开。",
        "Reinstall with scripts/install.sh.": "请用 scripts/install.sh 重新安装。",
        "sudo asked for a password.": "sudo 要求输入密码。",
        "Couldn’t arm the recovery backstop.": "无法启动恢复后盾。",
        "Couldn’t confirm the recovery backstop.": "无法确认恢复后盾。",
        "Couldn’t keep the Mac awake.": "无法保持 Mac 唤醒。",
        "Couldn’t give sleep back to macOS.": "无法将睡眠控制权交还 macOS。",
        "Couldn’t re-apply the sleep setting.": "无法重新应用睡眠设置。",
        "Couldn’t record the sleep setting on disk.": "无法将睡眠设置写入磁盘。",
        "Couldn’t turn on Low Power Mode.": "无法开启低电量模式。",
        "Couldn’t turn Low Power Mode back off.": "无法关闭低电量模式。",
        "Low Power Mode may still be on.": "低电量模式可能仍然开启。",
        "Couldn’t save the session to disk.": "无法将会话写入磁盘。",
        "Couldn’t remove the ended session from disk.": "无法从磁盘移除已结束的会话。",
        "Couldn’t start yet.": "暂时无法开始。",
        "Couldn’t start: the saved session can’t be read.": "无法开始：已保存的会话无法读取。",
        "%@ %@": "%@ %@",
        "%@ %@: %@.": "%@ %@：%@。",
        "%@ %@: %@; it could not be marked as refused (%@), so it still counts as not restored.": "%@ %@：%@；无法标记为已拒绝（%@），因此仍计为未恢复。",
        "%@ The file could not be moved aside (%@) and was left in place. If it became readable there, a relaunch could resume it, so Insomnia retries the rename and will not quit until it is gone. Remove it or move it out of %@.": "%@ 文件无法移到一旁（%@），已保留在原处。如果它在那里变为可读，重新启动可能恢复会话，因此 Insomnia 会重试重命名，并在它消失前不会退出。请删除它或移出 %@。",
        "%@ The file was moved, unopened, to %@.": "%@ 文件未打开即被移动到 %@。",
        "%@ and %@": "%@ 和 %@",
        "%@ are throttled": "%@ 正被限制",
        "%@ but the journal entry could not be cleared: %@; it will be retried": "%@ 但无法清除日志条目：%@；稍后重试",
        "%@ did not stop on SIGTERM and is left running, because killing it could leave a root pmset changing power settings outside the transaction. Nothing else was changed and the journal keeps its entries. Insomnia holds the recovery lock until it exits and will not quit or start a session before then. To stop it by hand: sudo kill %@.": "%@ 收到 SIGTERM 后未停止，仍在运行，因为强制终止可能让 root 权限的 pmset 在事务外改变电源设置。其他内容未改变，日志保留条目。Insomnia 会持有恢复锁直到它退出，在此之前不会退出或启动会话。手动停止：sudo kill %@。",
        "%@ exited 0, but the journal could not be read to clear its entry: %@; it will be retried": "%@ 以 0 退出，但无法读取日志以清除条目：%@；稍后重试",
        "%@ exited 0, but the journal could not be read to clear its entry: %@; low power mode is off, and the clear and the display write owed after it (%@) wait for the journal to read again": "%@ 以 0 退出，但无法读取日志以清除条目：%@；低电量模式已关闭，清除操作及其后的显示写入（%@）将等待日志再次可读。",
        "%@ has exited since, so another process holds it": "%@ 此后已退出，因此是另一个进程持有它",
        "%@ is still muted from a lid close; Insomnia restores it when it reconnects": "%@ 因合盖仍处于静音；重新连接后 Insomnia 会恢复它",
        "%@ is throttled": "%@ 正被限制",
        "%@ may still hold it, but Insomnia cannot confirm that pid %@ is still that command, so it names no process to stop": "%@ 可能仍持有它，但 Insomnia 无法确认 pid %@ 是否仍是该命令，因此不会指定要停止的进程",
        "%@ refused, nothing changed: %@": "%@ 已拒绝，未改变任何内容：%@",
        "%@ skipped, nothing changed: %@ is still running and holds the recovery lock until it exits (sudo kill %@ to stop it by hand)": "%@ 已跳过，未改变任何内容：%@ 仍在运行并持有恢复锁，直到退出（可手动执行 sudo kill %@）",
        "%@ skipped, nothing changed: %@": "%@ 已跳过，未改变任何内容：%@",
        "%@ skipped, nothing changed: %@%@": "%@ 已跳过，未改变任何内容：%@%@",
        "%@ still runs as pid %@ and holds it; stop it by hand with sudo kill %@": "%@ 仍以 pid %@ 运行并持有它；请手动执行 sudo kill %@",
        "%@ was not connected, so it is still muted. Insomnia restores its volume when it reconnects while Insomnia is running, or at the next launch.": "%@ 未连接，因此仍处于静音。Insomnia 运行时它重新连接，或下次启动时，会恢复音量。",
        "%@ was set since its restore was refused, but the saved value could not be cleared: %@; it will be retried": "%@ 在恢复被拒绝后被重新设置，但无法清除保存值：%@；稍后重试",
        "%@ were not connected, so they are still muted. Insomnia restores each one's volume when it reconnects while Insomnia is running, or at the next launch.": "%@ 未连接，因此仍处于静音。Insomnia 运行时它们重新连接，或下次启动时，会逐一恢复音量。",
        "%@%@ Insomnia retries in %@ s; do not quit until it is gone.": "%@%@ Insomnia 将在 %@ 秒后重试；在它消失前不要退出。",
        "%@, and %@": "%@，以及 %@",
        "%@. %@": "%@。%@",
        "%@. Insomnia has changed nothing and will not start or end sessions until the file is fixed or moved by hand; it is the only record of what a previous run changed.": "%@。Insomnia 未改变任何内容，在文件被手动修复或移走前不会启动或结束会话；这是上次运行所改内容的唯一记录。",
        "%@; Insomnia holds the recovery lock and will not quit until it exits (sudo kill %@ to stop it by hand)": "%@；Insomnia 持有恢复锁，在它退出前不会退出（可手动执行 sudo kill %@）",
        "1d 2h 30m": "1天 2小时 30分钟",
        "All other apps is behind the Edit Apps… button": "“其他所有应用”位于“编辑应用…”按钮之后",
        "Invalid App Nap entry. Preferences were left unchanged and the record was kept.": "App Nap 记录无效，未修改对应偏好设置，已保留记录。",
        "App Nap restored for %@ but the journal entry could not be cleared: %@; it will be retried": "已为 %@ 恢复 App Nap，但无法清除日志条目：%@；稍后重试",
        "Awake until %@": "保持唤醒至 %@",
        "Awake until %@, %@ left": "保持唤醒至 %@，剩余 %@",
        "Battery at %d%, below the %d% floor.": "电量 %d%，低于 %d% 阈值。",
        "Battery fell below %d%. Sleep is back to normal.": "电量低于 %d%。睡眠已恢复正常。",
        "Days, hours and minutes, such as 1d 2h 30m. Press Return to save.": "天、小时和分钟，例如 1天 2小时 30分钟。按回车保存。",
        "Ends at": "结束于",
        "Ends at %@": "结束于 %@",
        "Inactive": "未运行",
        "Keeping awake": "保持唤醒",
        "Open Insomnia": "打开 Insomnia",
        "Enter a duration greater than zero, such as 30m or 1h30m.": "请输入大于零的时长，例如 30分钟 或 1小时30分钟。",
        "Insomnia retries in %d s; do not quit until it is restored.": "Insomnia 将在 %d 秒后重试；恢复前不要退出。",
        "Insomnia retries in %d s; do not quit until state.json can be written.": "Insomnia 将在 %d 秒后重试；写入 state.json 前不要退出。",
        "The %@ instance changed or could not be verified. Reopen the menu and try again.": "%@ 实例已更换或无法验证，请重新打开菜单后重试。",
        "Multiple instances of %@ are running. Leave only one running and try again.": "%@ 有多个实例正在运行。请仅保留一个实例后重试。",
        "5 minutes left": "剩余 5 分钟",
        "Sleep is restored at %@.": "睡眠将在 %@ 恢复。",
        "Lid-close settings changed": "合盖设置已更改",
        "Settings save warning": "设置保存警告",
        "Settings changed, but could not be flushed to disk.": "设置已生效，但无法确认已持久保存到磁盘。",
        "Could not save settings. Check config.json and its permissions, then try again.": "设置保存失败。请检查 config.json 及其权限后重试。",
        "Could not restore the previous login item. Check Login Items in System Settings.": "无法恢复之前的登录项，请在系统设置中检查登录项。",
        "Login item: %@": "登录项：%@",
        "Login item: macOS reports it %@. Turn the switch on to register it again.": "登录项：macOS 报告为 %@。打开开关以重新注册。",
        "Mute audio is under When the lid closes": "“静音”位于“合盖时”下",
        "Not keeping your Mac awake": "未保持 Mac 唤醒",
        "Open Login Items": "打开登录项",
        "Sleep prevention enabled · recheck pending": "已开启防休眠，等待复查",
        "Sleep prevention confirmed at last check": "上次检查已确认防休眠生效",
        "Sleep status unavailable": "暂时无法读取防休眠状态",
        "Sleep correction awaiting verification": "已尝试恢复防休眠，等待复查",
        "Sleep is disabled by something other than Insomnia; to re-enable it: %@": "系统睡眠被 Insomnia 以外的因素禁用；要重新启用睡眠：%@",
        "Sleep is not held — this session is not keeping the Mac awake": "防休眠未生效，此会话无法让 Mac 保持唤醒",
        "Sleep still held with no session": "没有会话但睡眠仍被保持",
        "Start failed: %@": "启动失败：%@",
        "Starting session": "正在启动会话",
        "The battery level could not be read twice in a row, so the %d% floor could not be applied. Sleep is back to normal.": "连续两次无法读取电量，因此无法应用 %d% 阈值。睡眠已恢复正常。",
        "The duration cannot exceed %@.": "时长不能超过 %@。",
        "The next %@; the next workday if that hour has passed": "下一个 %@；若该时刻已过则为下一个工作日",
        "The recovery agent cannot restore output volume. Insomnia tries again in %d s while it runs, and at its next launch.": "恢复代理无法还原输出音量。Insomnia 运行时将在 %d 秒后重试，并在下次启动时再试。",
        "The recovery lock is busy: %@. Insomnia changes nothing until the lock is free.": "恢复锁忙：%@。锁释放前 Insomnia 不会改变任何内容。",
        "The recovery lock is held by another process, so nothing was changed. The session is still active; Insomnia retries in %d s.": "恢复锁被另一进程持有，因此未改变任何内容。会话仍有效；Insomnia 将在 %d 秒后重试。",
        "Thermal state is %@. The battery setting stays on until the thermal state returns to nominal.": "温度状态为 %@。电池供电时的低电量模式会保持开启，直到温度恢复正常。",
        "Thermal state is %@. The battery setting stays on until the Mac cools down.": "温度状态为 %@。电池供电时的低电量模式会保持开启，直到 Mac 冷却。",
        "Thermal state is back to %@.": "温度状态恢复为 %@。",
        "This update changed a lid-close setting: %@. %@": "本次更新更改了一项合盖设置：%@。%@",
        "This update changed a lid-close setting: %@. To change it back, choose Settings… from the Insomnia menu bar icon. %@": "本次更新更改了一项合盖设置：%@。要改回，请从 Insomnia 菜单栏图标选择“设置…”。%@",
        "This update changed two lid-close settings: %@. %@": "本次更新更改了两项合盖设置：%@。%@",
        "This update changed two lid-close settings: %@. To change them back, choose Settings… from the Insomnia menu bar icon. %@": "本次更新更改了两项合盖设置：%@。要改回，请从 Insomnia 菜单栏图标选择“设置…”。%@",
        "Time remaining": "剩余时间",
        "Unknown": "未知",
        "Waiting for approval in System Settings > General > Login Items. Turn the switch off to withdraw it.": "正在系统设置 → 通用 → 登录项中等待批准。关闭开关可撤回。",
        "\"All other apps\" now keep running when the lid closes": "“其他所有应用”现在在合盖时保持运行",
        "\"Mute audio\" is now on": "“静音”现已开启",
        "`%@`, left running by Insomnia since %@,": "“%@”自 %@ 起由 Insomnia 保持运行，",
        "app nap: %@; kept in the journal to restore": "App Nap：%@；已保留在日志中待恢复",
        "config.json could not be read; %@ keeps the original. Starting with defaults.": "无法读取 config.json；%@ 保留原文件。将以默认值启动。",
        "could not arm backstop: %@": "无法启动恢复后盾：%@",
        "could not arm recovery agent for the session on disk: %@; ending it": "无法为磁盘上的会话启动恢复代理：%@；正在结束会话",
        "could not check whether %@ is connected: %@; its saved volume stays": "无法检查 %@ 是否连接：%@；保留其保存音量",
        "could not clear low power mode: %@": "无法关闭低电量模式：%@",
        "could not clear the obsolete zero keyboard restore: %@; it will be retried": "无法清除过时的零键盘恢复记录：%@；稍后重试",
        "could not confirm backstop: %@": "无法确认恢复后盾：%@",
        "could not disable sleep: %@": "无法关闭睡眠：%@",
        "could not drop the saved volume of %@: %@": "无法清除 %@ 的保存音量：%@",
        "could not enable low power mode: %@": "无法开启低电量模式：%@",
        "could not journal sleep guard: %@; ending session": "无法记录睡眠保护设置：%@；正在结束会话",
        "could not journal the App Nap setting of %@: %@; its preferences are left unchanged": "无法记录 %@ 的 App Nap 设置：%@；其偏好设置未更改",
        "could not mark the %@ for retry: %@; it still counts as not restored, and Insomnia retries it itself until the journal takes the change": "无法将 %@ 标记为重试：%@；仍计为未恢复，Insomnia 会自行重试直到日志写入成功",
        "could not re-apply sleep guard: %@; ending session": "无法重新应用睡眠保护：%@；正在结束会话",
        "could not read the state of pid(s) %@; kept in the journal to retry": "无法读取 pid %@ 的状态；已保留在日志中待重试",
        "could not remove session.json: %@": "无法删除 session.json：%@",
        "could not restore App Nap for %@: %@; kept in the journal to retry": "无法为 %@ 恢复 App Nap：%@；已保留在日志中待重试",
        "could not restore audio on %@: %@; kept in the journal to retry": "无法恢复 %@ 的音频：%@；已保留在日志中待重试",
        "could not restore audio: %@": "无法恢复音频：%@",
        "could not restore display brightness: %@": "无法恢复屏幕亮度：%@",
        "could not restore keyboard backlight: %@": "无法恢复键盘背光：%@",
        "could not restore session.json after a failed start: %@": "启动失败后无法恢复 session.json：%@",
        "could not restore sleep: %@": "无法恢复睡眠：%@",
        "could not restore the brightness saved before the lid closed on this macOS build. %@ Set the level with the brightness keys or Control Center; the saved value stays in the journal for a version that can restore it": "此 macOS 版本无法恢复合盖前保存的亮度。%@ 请用亮度键或控制中心设置；保存值留在日志中，待可恢复的版本使用",
        "could not restore the brightness saved before the lid closed on this macOS build. %@ Set the levels with the brightness keys or Control Center; the saved values stay in the journal for a version that can restore them": "此 macOS 版本无法恢复合盖前保存的亮度。%@ 请用亮度键或控制中心设置；保存值留在日志中，待可恢复的版本使用",
        "could not restore the journal after a failed start: %@": "启动失败后无法恢复日志：%@",
        "could not resume pid(s) %@; kept in the journal to retry": "无法恢复 pid %@；已保留在日志中待重试",
        "could not write session: %@": "无法写入会话：%@",
        "display brightness restored but the journal entry could not be cleared: %@; it will be retried": "屏幕亮度已恢复，但无法清除日志条目：%@；稍后重试",
        "enabled": "已启用",
        "keyboard backlight restored but the journal entry could not be cleared: %@; it will be retried": "键盘背光已恢复，但无法清除日志条目：%@；稍后重试",
        "low power mode may be on and could not be switched off: %@; kept in the journal to retry": "低电量模式可能仍开启且无法关闭：%@；已保留在日志中待重试",
        "no version: this build has no Info.plist": "无版本：此构建没有 Info.plist",
        "not found by macOS": "macOS 未找到",
        "not registered": "未注册",
        "pid(s) %@ are stopped but journaled without identity, so Insomnia cannot prove it froze them and will not resume them. Either an older build recorded the pid alone, or a freeze stopped the pid and Insomnia quit, crashed or failed to write before the stop was confirmed in the journal. Check each one first, for example `ps -o pid,stat,lstart,command -p <pid>`, and only if it is a process you expected Insomnia to freeze run `kill -CONT <pid>`; the entry stays in the journal until resumed or gone": "pid %@ 已停止但日志未记录身份，Insomnia 无法证明是它冻结的，因此不会恢复。可能是旧版本只记录了 pid，或冻结后 Insomnia 在确认写入日志前退出、崩溃或写入失败。请先逐一检查，例如 `ps -o pid,stat,lstart,command -p <pid>`；只有确认是你期望 Insomnia 冻结的进程，才运行 `kill -CONT <pid>`。条目会保留在日志中，直到恢复或消失",
        "pmset reports SleepDisabled 1, but Insomnia has no session and did not set it, so it is left alone. To re-enable sleep: %@. Ending an Insomnia session also sets it to 0.": "pmset 报告 SleepDisabled 1，但 Insomnia 没有会话也未设置它，因此保持不变。要重新启用睡眠：%@。结束 Insomnia 会话也会将其设为 0。",
        "recovery agent could not be confirmed: %@": "无法确认恢复代理：%@",
        "session.json could not be read (%@) and could not be moved aside: %@; treated as expired and left in place": "无法读取 session.json（%@）且无法移到一旁：%@；视为已过期并保留在原处",
        "session.json could not be read (%@), so its end time is unknown. Insomnia treats the session as expired and undoes what its journal recorded.": "无法读取 session.json（%@），因此结束时间未知。Insomnia 将会话视为已过期，并撤销日志记录的内容。",
        "session.json could not be read and still could not be moved aside: %@": "无法读取 session.json，且仍无法移到一旁：%@",
        "session.json could not be read or moved aside (%@). If it became readable where it is, a relaunch could resume it and hold sleep again. Remove it or move it out of %@.": "无法读取或移走 session.json（%@）。如果它在原处变为可读，重新启动可能恢复该会话并再次阻止睡眠。请删除它或移出 %@。",
        "Could not remove session.json (%@). Recovery will retry cleanup.": "无法删除 session.json（%@）。恢复时将重试清理。",
        "session.json is not a session and still could not be moved aside: %@; left in place": "session.json 不是会话文件，且仍无法移到一旁：%@；已保留在原处",
        "session.json is not a valid session file (%@). It could not be moved aside (%@) and was left in place; Insomnia treats it as no session. Insomnia retries the rename and will not quit until it is gone. Remove it or move it out of %@.": "session.json 不是有效会话文件（%@）。无法移到一旁（%@），已保留在原处；Insomnia 将其视为无会话。Insomnia 会重试重命名，并在它消失前不会退出。请删除它或移出 %@。",
        "session.json is not a valid session file (%@). It was moved to %@; Insomnia treats it as no session.": "session.json 不是有效会话文件（%@）。已移动到 %@；Insomnia 将其视为无会话。",
        "session.json is not a valid session file and could not be moved aside (%@). Where it is, every launch and the recovery agent read it again. Remove it or move it out of %@.": "session.json 不是有效会话文件，且无法移到一旁（%@）。它在原处会被每次启动和恢复代理再次读取。请删除它或移出 %@。",
        "session.json unreadable (%@) and could not be moved aside: %@; left in place and treated as no session": "session.json 不可读（%@）且无法移到一旁：%@；保留在原处并视为无会话",
        "session.json, which could not be read, was moved, unopened, to %@.": "无法读取的 session.json 未打开即被移动到 %@。",
        "session.json, which is not a valid session file, was moved to %@.": "非有效会话文件的 session.json 已移动到 %@。",
        "start refused, nothing changed: session.json could not be read (%@). Remove it or move it out of %@, then start again": "启动被拒绝，未改变任何内容：无法读取 session.json（%@）。请删除它或移出 %@，然后重试",
        "state.json could not record %@": "state.json 无法记录 %@",
        "unknown status %d": "未知状态 %d",
        "waiting for approval": "等待批准",
        "Some changes are also still journaled.": "部分更改仍记录在日志中。",
        " Some changes are also still journaled.": " 部分更改仍记录在日志中。",
        "A previous session left changes behind. Sleep is back to normal.": "之前的会话留下未撤销的更改。睡眠已恢复正常。",
        "A previous session left changes behind; everything has been undone.": "之前的会话留下未撤销的更改；现已全部撤销。",
        "Back above the floor.": "已回到阈值以上。",
        "Could not read %@'s profile arguments. The browser was left running.": "无法读取 %@ 的配置参数，浏览器仍在运行。",
        "%@ quit but could not be relaunched. Open it yourself.": "%@ 已退出，但无法重新打开。请手动打开。",
        "Browser not relaunched": "浏览器未重新打开",
        "Charger connected.": "已连接电源。",
        "Ended by you. Sleep is back to normal.": "由你结束。睡眠已恢复正常。",
        "Insomnia could not arm its recovery agent for the session found on disk, so it ended the session. Sleep is back to normal.": "Insomnia 无法为磁盘上发现的会话启动恢复代理，因此已结束该会话。睡眠已恢复正常。",
        "Insomnia could not disable sleep, so no session was started. Sleep is back to normal.": "Insomnia 无法关闭睡眠，因此未启动会话。睡眠已恢复正常。",
        "Insomnia quit. Sleep is back to normal.": "Insomnia 已退出。睡眠已恢复正常。",
        "Low Power Mode off for battery use": "已关闭电池供电时的低电量模式",
        "Low Power Mode on for battery use": "已开启电池供电时的低电量模式",
        "Low Power Mode on": "低电量模式已开启",
        "Network recovered": "网络已恢复",
        "Power command still running": "电源命令仍在运行",
        "Recovery journal unreadable": "恢复日志不可读",
        "Restore incomplete": "恢复未完成",
        "Session ended": "会话已结束",
        "Session file unreadable": "会话文件不可读",
        "Session not ended": "会话未结束",
        "Session not started": "会话未启动",
        "Session restored": "会话已恢复",
        "Settings file unreadable": "设置文件不可读",
        "Sleep is back on": "睡眠已恢复",
        "Sleep is disabled by something else": "系统睡眠被其他因素禁用",
        "Sleep restored": "睡眠已恢复",
        "Sleep was turned back on during this session and Insomnia could not turn it off again, so closing the lid will sleep this Mac. Insomnia tries again every 30 seconds.": "会话期间睡眠被重新打开，Insomnia 无法再次关闭，因此合盖会使 Mac 休眠。Insomnia 每 30 秒重试一次。",
        "The recovery agent cannot restore display brightness or keyboard backlight. Insomnia tries again when a later session ends, and at its next launch.": "恢复代理无法还原屏幕亮度或键盘背光。Insomnia 会在后续会话结束时和下次启动时重试。",
        "The recovery agent retries every minute.": "恢复代理每分钟重试。",
        "Thermal rules are off.": "温度规则已关闭。",
        "Thermal state is critical. Sleep is back to normal.": "温度状态为严重。睡眠已恢复正常。",
        "Time is up. Sleep is back to normal.": "时间到。睡眠已恢复正常。",
        "a reading of the display brightness kept after a refused restore": "恢复被拒后保留的屏幕亮度读数",
        "could not hold the display on until the session ends, so the display can sleep and lock the screen; turn \"Keep the screen on and unlocked\" off and on in Settings to try again": "无法在会话结束前保持屏幕开启，因此屏幕可能休眠并锁屏；请在设置中关闭再打开“保持屏幕开启且不锁定”后重试",
        "could not release the display hold, so the display stays on and the screen does not lock on its own; quit Insomnia to release it": "无法释放屏幕保持，因此屏幕会一直开启且不会自行锁屏；退出 Insomnia 可释放",
        "some changes could not be undone": "部分更改未能撤销",
        "start refused: the previous session is still being ended; retrying shortly": "启动被拒绝：上一会话仍在结束中，稍后重试",
        "that a brightness kept after a refused restore is settled": "恢复被拒后保留的亮度已稳定",
    ]

    /// Translate a format string with integer placeholders. The dictionary
    /// keeps the same `%d` positions as the English source.
    static func tr(_ english: String, _ arguments: Int...) -> String {
        substitute(tr(english), arguments.map(String.init))
    }

    /// One pass over `template`: each `%@` or `%d` consumes the next
    /// argument, `%%` stays literal, and inserted text is appended verbatim
    /// without being scanned again.
    private static func substitute(_ template: String, _ arguments: [String]) -> String {
        var result = ""
        var nextArgument = 0
        var index = template.startIndex
        while index < template.endIndex {
            let char = template[index]
            if char == "%" {
                let afterPercent = template.index(after: index)
                if afterPercent < template.endIndex {
                    let placeholder = template[afterPercent]
                    if placeholder == "%" {
                        result.append("%%")
                        index = template.index(after: afterPercent)
                        continue
                    }
                    if placeholder == "@" || placeholder == "d" {
                        if nextArgument < arguments.count {
                            result.append(arguments[nextArgument])
                            nextArgument += 1
                        } else {
                            result.append("%")
                            result.append(placeholder)
                        }
                        index = template.index(after: afterPercent)
                        continue
                    }
                }
            }
            result.append(char)
            index = template.index(after: index)
        }
        return result
    }
}
