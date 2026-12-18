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

    /// Translate a format string with positional `%@` placeholders.
    static func tr(_ english: String, _ arguments: String...) -> String {
        let template = tr(english)
        var result = template
        for argument in arguments {
            guard let range = result.range(of: "%@") else { break }
            result.replaceSubrange(range, with: argument)
        }
        return result
    }

    private static let zh: [String: String] = [
        // General settings
        "General": "通用",
        "Menu bar": "菜单栏",
        "Language": "语言",
        "English": "English",
        "简体中文": "简体中文",
        "Start or end a session with a double click": "双击开始或结束防休眠",
        "On: double-click starts the default length or ends the session; a single click opens the menu and Option-click opens the pills. Off: a click opens the pills.": "开启：双击开始默认时长或结束会话；单击打开菜单，Option-单击打开时长输入框。关闭：单击打开时长输入框。",
        "On: double-click starts the default length or ends the session; a single click opens the menu and Option-click opens the panel. Off: a click opens the panel.": "开启：双击开始默认时长或结束会话；单击打开菜单，Option-单击打开面板。关闭：单击打开面板。",
        "On: double-click starts the default length or ends the session; a single click opens the menu and Option-click opens the popover. Off: a click opens the popover.": "开启：双击开始默认时长或结束会话；单击打开菜单，Option-单击打开弹窗。关闭：单击打开弹窗。",
        "On: double-click starts or ends the session; a single click opens the menu. Hold still ends.": "开启：双击开始或结束会话；单击打开菜单。长按仍可结束。",
        "Default session length": "默认防休眠时长",
        "Default field": "默认字段",
        "Today": "今天",
        "The pill that is focused when the pills open, or Today for a session ending at the chosen Beijing hour": "打开时长输入框时聚焦的字段；选择“今天”则防休眠到指定的北京时间整点",
        "Countdown": "倒计时",
        "Time left": "剩余时间",
        "End time": "结束时间",
        "What the menu bar shows during a session": "会话期间菜单栏显示的内容",
        "Show the countdown in the menu bar": "在菜单栏显示倒计时",
        "Off: the eye alone shows a session, open while one runs and closed when none does. Right-click it for the time left and End session; click it to add time.": "关闭：仅用眼睛图标表示会话，运行时张开、未运行时闭合。右键查看剩余时间和结束会话；单击可延长时间。",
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
        "Start": "开始",
        "Extend": "延长",
        "Custom": "自定义",
        "Add App": "添加应用",
        "Choose…": "选择…",
        "Remove": "移除",
        "Add": "添加",
        "Edit…": "编辑…",
        "Set Up…": "设置…",
        "Apps": "应用",
        "All other apps": "其他所有应用",
        "Keep running": "保持运行",
        "Freeze when lid closes": "合盖时冻结",
        "Freeze Docker Desktop when it's idle": "空闲时冻结 Docker Desktop",
        "Only when no containers are running. A container that starts at that moment is frozen too.": "仅在无容器运行时；此时启动的容器也会被冻结。",
        "Turn off App Nap for apps that keep running": "为保持运行的应用关闭 App Nap",
        "Keeps them at full speed in the background during a session.": "会话期间让它们在后台全速运行。",
        "Apps that keep running are never frozen or slowed down during a session. Listed apps this Mac doesn’t have are left out.": "保持运行的应用在会话期间不会被冻结或降速。此 Mac 未安装的应用不会列出。",
        "Apple apps, Docker Desktop and apps agents rely on, such as editors, terminals, browsers and meeting apps, keep running. Would freeze now: %@": "Apple 应用、Docker Desktop，以及 agent 依赖的编辑器、终端、浏览器和会议应用会保持运行。现在会冻结：%@",
        "nothing else": "无其他应用",
        "Hours": "小时",
        "Minutes": "分钟",
        "Days": "天",
        "Up to %@ days": "最多 %@ 天",
        "Hotspot name": "热点名称",
        "Choose or type a name": "选择或输入名称",
        "Password": "密码",
        "Required": "必填",
        "Location access": "位置权限",
        "macOS needs it to show Wi-Fi network names. Insomnia never reads your location.": "macOS 需要它显示 Wi-Fi 网络名称。Insomnia 从不读取你的位置。",
        "iPhone hotspot": "iPhone 热点",
        "If Wi-Fi drops during a session, Insomnia joins this hotspot. The password stays in your login keychain; after a reinstall, enter it again.": "会话期间 Wi-Fi 断开时，Insomnia 会加入此热点。密码保存在登录钥匙串中；重新安装后需要重新输入。",
        "Allow…": "允许…",
        "Open Location Services": "打开定位服务",
        "Type \"continue\" into tmux after an outage": "断网后在 tmux 中输入“continue”",
        "After": "断网",
        "%@ s offline": "%@ 秒后",
        "Only panes marked with this command are nudged. Mark a pane you don’t type in.": "仅提示带此标记的窗格。请标记一个你不输入内容的窗格。",
        "Press Enter after continue": "输入 continue 后按回车",
        "Enter also submits anything already typed in that pane.": "回车会同时提交该窗格中已输入的内容。",
        "Pane": "窗格",
        "Not set up": "未设置",
        "Never": "从不",

        // Menu bar style and click wording
        "Pills": "输入框",
        "Compact": "紧凑",
        "Minimal": "极简",
        "Popover": "弹窗",
        "Duration pills and the countdown beside the eye.": "眼睛图标旁显示时长输入框和倒计时。",
        "Only the eye. A click opens the pills in a panel.": "仅显示眼睛图标。单击在面板中打开时长输入框。",
        "A ring for the time left. Click adds, hold ends.": "用圆环显示剩余时间。单击延长，长按结束。",
        "The eye and its countdown. Any click opens a popover.": "眼睛图标和倒计时。单击打开弹窗。",

        // Lid-close section
        "When the lid closes": "合盖时",
        "Lock the screen": "锁定屏幕",
        "On: closing the lid during a session locks the screen, and opening it asks for your login password. Command-line agents and browser automation keep running; agents that work through the screen, such as computer use, wait until you sign in. Off: the Mac stays signed in with the lid closed. A lid closed on an external display does not lock until the display is unplugged.": "开启：会话期间合盖会锁定屏幕，开盖后需输入登录密码。命令行 agent 和浏览器自动化继续运行；通过屏幕操作的 agent（如 computer use）需等你登录。关闭：合盖时保持登录状态。外接显示器合盖后，拔掉显示器前不会锁定。",
        "Turn off the display and keyboard backlight": "关闭屏幕和键盘背光",
        "Mute audio": "静音",
        "On Mac laptops with Apple silicon or a T2 chip, closing the lid disconnects the built-in microphone in hardware. Recording a meeting with the lid closed needs AirPods or an external mic.": "在搭载 Apple 芯片或 T2 芯片的 Mac 笔记本上，合盖会在硬件层面断开内置麦克风。合盖录制会议需要使用 AirPods 或外接麦克风。",
        "Turn on Low Power Mode": "开启低电量模式",
        "Off by default. When on, the display never turns off on its own during a session, so the screen saver never starts and the screen never locks while idle, and agents that drive the screen keep working. With the lid closed the display goes to brightness 0 instead of sleeping. \"Lock the screen\" under When the lid closes still locks it at a lid close. When the session ends, idle display sleep and the lock come back. Anyone who opens the Mac during the session finds it unlocked, unless a lid close locked it.": "默认关闭。开启后，会话期间屏幕不会自行关闭，屏保不会启动，空闲时也不会锁屏，操作屏幕的 agent 可继续工作。合盖时屏幕亮度降为 0 而不是休眠。“合盖时”下的“锁定屏幕”仍会在合盖时锁定。会话结束后，空闲休眠和锁屏恢复。会话期间打开 Mac 的人会发现它未锁定，除非合盖已锁定。",
        "Edit Apps…": "编辑应用…",

        // Battery and network sections
        "Battery": "电池",
        "If Wi-Fi drops": "Wi-Fi 断开时",
        "Turn on Low Power Mode below": "低于以下电量时开启低电量模式",
        "End the session below": "低于以下电量时结束会话",
        "Stays below the Low Power Mode level. Moving one onto the other moves it along, and Never for Low Power Mode turns this off.": "保持低于低电量模式阈值。移动其中一个会带动另一个；低电量模式设为“从不”会关闭此项。",
        "Protect against overheating": "防止过热",
        "Turns on Low Power Mode when the Mac runs hot, and ends the session if it gets critically hot.": "Mac 发热时开启低电量模式；温度过高时结束会话。",
        "Keep Low Power Mode on until the Mac fully cools": "保持低电量模式直到 Mac 完全冷却",
        "On: Low Power Mode turned on for heat stays on until the thermal state is back to nominal. Off: it goes off once the state drops below serious, so full speed comes back sooner, but the mode can switch on and off again as the Mac heats up.": "开启：因发热开启的低电量模式会持续到温度状态恢复正常。关闭：温度低于严重时即关闭，更快恢复全速，但 Mac 再次升温时可能反复开关。",
        "Join an iPhone hotspot": "加入 iPhone 热点",

        // Menu rows and actions
        "Time left: %@": "剩余时间：%@",
        "Relaunch %@ unthrottled": "重新打开 %@ 并解除限制",
        "Stop waiting for %@": "停止等待 %@",
        "Lid: closed": "合盖：已合上",
        "Lid: open": "合盖：已打开",
        "%@% charging": "%@% 充电中",
        "Thermal: %@": "温度：%@",
        "Wi-Fi: %@": "Wi-Fi：%@",
        "Low Power Mode set by Insomnia": "Insomnia 已开启低电量模式",
        "1 app frozen": "已冻结 1 个应用",
        "%d apps frozen": "已冻结 %d 个应用",
        "Docker paused": "Docker 已暂停",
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
    ]

    /// Translate a format string with integer placeholders. The dictionary
    /// keeps the same `%d` positions as the English source.
    static func tr(_ english: String, _ arguments: Int...) -> String {
        let template = tr(english)
        var result = template
        for argument in arguments {
            guard let range = result.range(of: "%d") else { break }
            result.replaceSubrange(range, with: String(argument))
        }
        return result
    }
}
