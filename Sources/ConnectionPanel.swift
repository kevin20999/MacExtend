import AppKit
import SwiftUI

private let selectionBlue = Color(red: 0.225, green: 0.45, blue: 0.94)

private extension NearbyReceiver {
    var endpointLabel: String { "\(name) · \(mode.label) · \(address):\(port.rawValue)" }
}


private extension ConnectionUse {
    var title: String {
        switch self {
        case .display: return "纯扩展屏"
        case .combined: return "扩展屏＋键鼠"
        }
    }

    var symbol: String {
        switch self {
        case .display: return "rectangle.on.rectangle"
        case .combined: return "display"
        }
    }
}

// Rows keep showing the active configuration even while changes are locked.
private struct OptionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.75 : 1)
    }
}

private struct ActionStyle: ButtonStyle {
    let primary: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 22, weight: .semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .foregroundColor(primary ? .white : .primary)
            .background(primary ? selectionBlue : Color.primary.opacity(0.14))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .opacity(enabled ? (configuration.isPressed ? 0.76 : 1) : 0.46)
            .contentShape(Rectangle())
    }
}

private struct SelectionField<Choices: View>: View {
    let title: String
    let value: String
    let icon: String
    let locked: Bool
    let connected: Bool
    @ViewBuilder var choices: () -> Choices

    var body: some View {
        HStack(spacing: 0) {
            Text(title).fontWeight(.medium).frame(width: 96, alignment: .leading)
            if locked {
                field
            } else {
                let menu = Menu(content: choices, label: { field })
                    .accessibilityLabel(Text(title))
                    .accessibilityValue(Text(value))
                if #available(macOS 13, *) {
                    menu.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                } else if #available(macOS 12, *) {
                    menu.menuStyle(.borderlessButton).menuIndicator(.hidden)
                } else {
                    menu.menuStyle(BorderlessButtonMenuStyle(showsMenuIndicator: false))
                }
            }
        }
        .font(.system(size: 18, weight: .medium))
    }

    private var field: some View {
        HStack(spacing: 14) {
            Image(systemName: icon).frame(width: 32)
            Text(value).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if connected {
                Label("已连接", systemImage: "circle.fill")
                    .labelStyle(ConnectionBadge())
                    .fixedSize()
            } else if !locked {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 46)
        .background(Color.primary.opacity(0.08))
        .cornerRadius(10)
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.16)))
        .contentShape(Rectangle())
    }
}

@available(macOS 12, *)
private struct CodeFocus: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.focused($focused).onAppear { focused = true }
    }
}

private extension View {
    @ViewBuilder func focusCodeOnAppear() -> some View {
        if #available(macOS 12, *) { modifier(CodeFocus()) }
        else { self }
    }
}

private struct ConnectionBadge: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) {
            configuration.icon.font(.system(size: 9)).foregroundColor(.green)
            configuration.title.font(.system(size: 16))
        }
    }
}

struct ConnectionPanel: View {
    @ObservedObject var app: AppController
    @Environment(\.colorScheme) private var theme
    private var locked: Bool { app.host != nil || app.receiver != nil }
    private var mode: ConnectionUse { app.host?.connectionUse ?? app.selectedConnectionUse }
    private var receiverName: String { app.selectedReceiver?.name ?? "另一台 Mac" }
    private var canSwitch: Bool { app.connected && app.host?.canShareInput == true }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("Mac 扩展屏")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundColor(Color.primary.opacity(0.88))
                Spacer()
                HStack(spacing: 0) {
                    roleButton(false)
                    roleButton(true)
                }
                .padding(1)
                .background(Color.primary.opacity(0.08))
                .cornerRadius(10)
                .disabled(locked)
            }
            .padding(.leading, 108)
            .padding(.trailing, 15)
            .frame(height: 58)
            Divider()
            VStack(spacing: 0) {
                if app.isReceiver {
                    receiverOptions
                } else {
                    hostOptions
                }
            }
            .padding(.horizontal, 34)
            .padding(.top, 32)
            .padding(.bottom, 28)
        }
        .frame(minWidth: 640, minHeight: 486)
        .background(theme == .dark ? Color(white: 0.13) : Color(white: 0.97))
        .ignoresSafeArea()
    }

    private func roleButton(_ receiver: Bool) -> some View {
        let active = app.isReceiver == receiver
        return Button(action: { app.selectRole(receiver: receiver) }) {
            Text(receiver ? "接收端" : "主机")
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(.primary)
                .opacity(active ? 1 : 0.75)
                .frame(width: 94, height: 32)
                .background(active ? (theme == .dark ? Color(white: 0.38) : .white) : Color.clear)
                .cornerRadius(9)
                .contentShape(Rectangle())
        }
        .buttonStyle(OptionStyle())
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var deviceLabel: String {
        if app.useDirectCode { return "备用直连码" }
        guard let device = app.selectedReceiver else { return "正在查找接收端…" }
        return device.name + " · " + device.mode.label
    }

    private var hostOptions: some View {
        Group {
            SelectionField(title: "接收端", value: deviceLabel, icon: "laptopcomputer",
                           locked: locked, connected: app.connected) {
                ForEach(app.selectableDevices, id: \.endpointLabel) { device in
                    Button(device.endpointLabel) {
                        app.chooseReceiver(device)
                    }
                }
                if app.useDirectCode {
                    Button("自动查找接收端") { app.chooseReceiver(app.nearbyChoices.first) }
                } else {
                    Divider()
                    Button("使用备用直连码…") { app.chooseReceiver(nil, direct: true) }
                }
            }
            if !app.useDirectCode, !app.enteringDigits, let device = app.selectedReceiver, device.wiredID != nil {
                linkSelector(device)
            }
            if app.enteringDigits || (app.useDirectCode && !locked) {
                VStack(spacing: 20) {
                    Text(app.enteringDigits ? "输入接收端显示的 6 位数字" : "粘贴接收端的备用直连码")
                        .font(.system(size: 21, weight: .medium))
                    TextField(app.enteringDigits ? "6 位数字" : "备用直连码", text: $app.input,
                              onCommit: app.connect)
                        .textFieldStyle(PlainTextFieldStyle())
                        .focusCodeOnAppear()
                        .font(.system(size: app.enteringDigits ? 34 : 17, design: .monospaced))
                        .multilineTextAlignment(.center)
                        .padding(12)
                        .frame(maxWidth: app.enteringDigits ? 270 : .infinity)
                        .background(Color.primary.opacity(0.08))
                        .cornerRadius(10)
                }
                .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 18) {
                        modes
                        SpeakerControls(mixer: app.mixer)
                        if let device = app.fileDevice, device.mode == .thunderbolt || device.mode == .wifi {
                            FileSharingRow(files: app.files, device: device, authenticated: app.verifiedFileDevice)
                                .id(device.endpointLabel)
                        }
                    }.padding(.vertical, 8)
                }
            }
            let notice = app.linkNotice ?? app.status
            if !app.connected || !notice.isEmpty {
                Text(notice)
                    .font(.system(size: 14))
                    .lineLimit(2)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 40)
            }
            hostActions.padding(.top, app.connected && notice.isEmpty ? 12 : 0)
        }
    }

    private func linkSelector(_ device: NearbyReceiver) -> some View {
        let routes = device.routes(in: app.nearbyChoices)
        let highlight = theme == .dark ? Color.white.opacity(0.17) : Color.white
        return HStack(spacing: 0) {
            Text("连接方式").frame(width: 96, alignment: .leading)
            HStack(spacing: 2) {
                ForEach([LinkMode.automatic] + LinkMode.priority, id: \.self) { link in
                    let selected = link == app.linkPreference
                    let available = link == .automatic || routes.contains { $0.mode == link }
                    Button(action: { app.selectLink(link) }) {
                        Text(link.label)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(Color.primary.opacity(selected ? 1 : 0.74))
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background(RoundedRectangle(cornerRadius: 7).fill(selected ? highlight : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(OptionStyle())
                    .disabled(!available)
                    .opacity(available || selected ? 1 : 0.5)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.075)))
            .disabled(locked && !app.connected)
        }
        .font(.system(size: 18, weight: .medium))
        .padding(.top, 16)
    }

    private var modes: some View {
        VStack(spacing: 0) {
            ForEach([ConnectionUse.display, .combined], id: \.rawValue) { use in
                modeRow(use)
                if app.connected && mode == use && app.guideExpanded { inlineHelp }
            }
        }
    }

    private func hint(_ use: ConnectionUse) -> String {
        if !app.supports(use), app.selectedReceiver?.mode == .localNetwork || app.useDirectCode {
            return "需要已配对的 Wi-Fi 或有线直连"
        }
        if !app.supports(use), app.selectedReceiver != nil { return "请更新接收端" }
        switch use {
        case .display: return "把另一台 Mac 当副屏"
        case .combined: return "一套键鼠控制两台 Mac"
        }
    }

    private var inlineHelp: some View {
        VStack(alignment: .leading, spacing: 20) {
            if mode == .combined {
                if app.preparingSpace {
                    Text("正在准备桌面切换…")
                } else if canSwitch && app.hasControlSpace {
                    SwipeGuide(receiverName: receiverName, returning: app.sharedInputRequested)
                } else if canSwitch {
                    Text("点下方按钮切换桌面，把鼠标移到另一台 Mac 上就能控制它。\n按 ⌃⌥Esc（Control + Option + Esc）返回扩展桌面。")
                } else {
                    Text("当前连接仅支持扩展屏。")
                }
                Rectangle().fill(Color.black.opacity(0.25)).frame(height: 1)
            }
            DisplayArrangement()
        }
        .foregroundColor(Color(red: 0.22, green: 0.18, blue: 0.10))
        .padding(.horizontal, 24)
        .padding(.vertical, 21)
        .background(PaperNote())
        .padding(.bottom, 4)
    }

    private func modeRow(_ use: ConnectionUse) -> some View {
        let selected = mode == use
        let disabled = locked || !app.supports(use)
        let compact = app.connected || !app.mixer.routes.isEmpty
        return Button(action: { app.chooseMode(use) }) {
            HStack(spacing: 0) {
                Image(systemName: use.symbol)
                    .font(.system(size: compact ? 25 : 29))
                    .scaleEffect(x: use == .display ? -1 : 1, y: 1)
                    .overlay(Group {
                        if use == .combined {
                            Image(systemName: "cursorarrow").font(.system(size: 12)).offset(y: -3)
                        }
                    })
                    .foregroundColor(selected ? selectionBlue : .primary)
                    .frame(width: compact ? 44 : 62)
                    .padding(.trailing, compact ? 12 : 18)
                Text(use.title)
                    .font(.system(size: compact ? 20 : 24, weight: .semibold))
                    .frame(width: compact ? 166 : 186, alignment: .leading)
                Text(hint(use))
                    .font(.system(size: compact ? 16 : 19))
                    .foregroundColor(Color.primary.opacity(0.73))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                Spacer(minLength: 4)
                if app.connected && selected { Color.clear.frame(width: 110, height: 1) }
                Circle()
                    .fill(selected ? Color.white : .clear)
                    .overlay(Circle().strokeBorder(selected ? selectionBlue : Color.secondary,
                                                  lineWidth: selected ? 6 : 2))
                    .frame(width: 24, height: 24)
                    .padding(.trailing, 11)
                    .accessibilityHidden(true)
            }
            .foregroundColor(.primary)
            .frame(maxWidth: .infinity, minHeight: compact ? 66 : 78, maxHeight: compact ? 66 : .infinity)
            .overlay(Color.primary.opacity(app.connected && selected ? 0 : 0.11).frame(height: 1), alignment: .bottom)
            .contentShape(Rectangle())
            .opacity(disabled && !selected ? 0.72 : 1)
        }
        .buttonStyle(OptionStyle())
        .disabled(disabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .overlay(Group {
            if app.connected && selected {
                Button(action: app.toggleGuide) {
                    HStack(spacing: 6) {
                        Text(app.guideExpanded ? "收起说明" : "使用说明")
                        Image(systemName: app.guideExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.accentColor)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(Color.accentColor.opacity(0.10)).cornerRadius(8)
                }.buttonStyle(PlainButtonStyle())
                .padding(.trailing, 50)
            }
        }, alignment: .trailing)
    }

    private var switchTitle: String {
        return app.sharedInputRequested ? "返回扩展桌面" : "切到\(receiverName) 的桌面"
    }

    private var hostActions: some View {
        HStack(spacing: 14) {
            if app.host != nil {
                Button(app.connected ? "断开连接" : "取消连接", action: app.disconnect)
                    .buttonStyle(ActionStyle(primary: false))
                    .frame(width: canSwitch || app.enteringDigits ? 204 : nil)
                if app.enteringDigits {
                    Button("验证数字", action: app.connect).buttonStyle(ActionStyle(primary: true))
                } else if canSwitch {
                    Button(switchTitle, action: app.toggleSharedInput)
                        .buttonStyle(ActionStyle(primary: true))
                        .disabled(app.preparingSpace)
                }
            } else {
                let title = app.selectedReceiver.map { "连接" + $0.name } ?? "连接扩展屏"
                Button(title, action: app.connect)
                    .buttonStyle(ActionStyle(primary: true))
                    .disabled(app.useDirectCode ? app.input.isEmpty : app.selectedReceiver == nil || app.missingRoute)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var receiverOptions: some View {
        Group {
            SelectionField(title: "连接方式", value: app.selectedLink.label,
                           icon: app.selectedLink == .thunderbolt ? "bolt.fill" : app.selectedLink == .usb ? "cable.connector" : app.selectedLink == .automatic ? "arrow.triangle.swap" : "wifi",
                           locked: locked, connected: app.connected) {
                Button("自动选择") { app.changeLink(.automatic) }
                Button("USB-C 直连") { app.changeLink(.usb) }
                Button("Wi-Fi（已配对）") { app.changeLink(.wifi) }
                Button("雷雳直连") { app.changeLink(.thunderbolt) }
                Button("局域网") { app.changeLink(.localNetwork) }
            }
            if app.selectedLink != .automatic, app.localChoices.count > 1, !locked {
                Picker("接收地址", selection: Binding(
                    get: { app.localChoices.firstIndex(where: { $0 == app.selectedAddress }) ?? 0 },
                    set: { if app.localChoices.indices.contains($0) { app.selectedAddress = app.localChoices[$0] } }
                )) {
                    ForEach(Array(app.localChoices.enumerated()), id: \.offset) { index, address in
                        Text(verbatim: "\(address.ip)（\(address.interface)）").tag(index)
                    }
                }.padding(.top, 14)
            }
            VStack(spacing: 14) {
                if app.generated.isEmpty {
                    Image(systemName: app.connected ? "checkmark.circle.fill" : "rectangle.on.rectangle")
                        .foregroundColor(.blue).font(.system(size: 52))
                    Text(receiverTitle).font(.system(size: 23, weight: .semibold))
                } else {
                    Text("配对码").font(.system(size: 18)).foregroundColor(.secondary)
                    Text(app.generated).font(.system(size: 48, weight: .semibold, design: .monospaced))
                        .tracking(6)
                }
                Text(app.status.isEmpty && !locked ? "开始接收后，在主机上选择这台 Mac。" : app.status)
                    .font(.system(size: 18)).foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            ShareSetup()
            HStack(spacing: 14) {
                if app.awaitingApproval {
                    Button("拒绝", action: app.declineConnection)
                        .buttonStyle(ActionStyle(primary: false)).frame(width: 204)
                    Button("允许连接", action: app.approveConnection)
                        .buttonStyle(ActionStyle(primary: true))
                } else {
                    if app.backupCode != nil, app.generated.isEmpty, !app.connected {
                        Button("复制备用直连码", action: app.copyCode).buttonStyle(ActionStyle(primary: false))
                    }
                    Button(locked ? "停止接收" : "开始接收", action: app.toggleReceiver)
                        .buttonStyle(ActionStyle(primary: !locked))
                }
            }
        }
    }

    private var receiverTitle: String {
        if app.connected { return "已连接到主机" }
        return app.receiver == nil ? "将这台 Mac 用作接收端" : "等待主机连接"
    }
}

private struct PaperNote: View {
    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let fold: CGFloat = 26
            let crease = width - fold
            Path { path in
                path.move(to: .zero)
                path.addLine(to: CGPoint(x: crease, y: 0))
                path.addLine(to: CGPoint(x: width, y: fold))
                path.addLine(to: CGPoint(x: width, y: height))
                path.addLine(to: CGPoint(x: 0, y: height))
                path.closeSubpath()
            }
            .fill(LinearGradient(colors: [
                Color(red: 1, green: 0.936, blue: 0.658),
                Color(red: 1, green: 0.966, blue: 0.788)
            ], startPoint: .top, endPoint: .bottom))
            Path { path in
                path.move(to: CGPoint(x: crease, y: 0))
                path.addLine(to: CGPoint(x: crease, y: fold - 5))
                path.addQuadCurve(to: CGPoint(x: crease + 5, y: fold),
                                  control: CGPoint(x: crease, y: fold))
                path.addLine(to: CGPoint(x: width, y: fold))
                path.closeSubpath()
            }
            .fill(Color(red: 0.928, green: 0.797, blue: 0.414))
            .shadow(color: Color.black.opacity(0.17), radius: 2, x: -1, y: 2)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .shadow(color: Color.black.opacity(0.19), radius: 4, y: 3)
    }
}

private struct GuideIcon: View {
    enum Kind { case desktop, swipe(Bool), arrangement }
    let kind: Kind
    private let ink = Color(red: 0.38, green: 0.29, blue: 0.10)

    private func outline(_ w: CGFloat, _ h: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 3)
            .strokeBorder(ink, lineWidth: 1.6)
            .frame(width: w, height: h)
    }

    var body: some View {
        ZStack {
            switch kind {
            case .desktop:
                VStack(spacing: 0) {
                    outline(28, 18)
                        .background(RoundedRectangle(cornerRadius: 3).fill(ink.opacity(0.15)))
                        .overlay(Image(systemName: "cursorarrow").font(.system(size: 10)))
                    Rectangle().frame(width: 3, height: 2)
                    Capsule().frame(width: 12, height: 2)
                }
            case .swipe(let left):
                outline(28, 22)
                VStack(spacing: 1) {
                    Image(systemName: left ? "arrow.left" : "arrow.right").font(.system(size: 8, weight: .bold))
                    HStack(spacing: 1.5) {
                        ForEach(0..<4) { index in
                            Capsule().frame(width: 2.5, height: 6)
                                .offset(y: [1, -1, 0, 1][index])
                        }
                    }
                }
            case .arrangement:
                outline(20, 15).offset(x: -4, y: -3.5)
                outline(20, 15)
                    .background(RoundedRectangle(cornerRadius: 3).fill(Color(red: 1, green: 0.96, blue: 0.76)))
                    .offset(x: 4, y: 3.5)
            }
        }
        .frame(width: 28, height: 22)
        .foregroundColor(ink)
        .accessibilityHidden(true)
    }
}

private struct SwipeGuide: View {
    let receiverName: String
    let returning: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(returning ? "如何切回扩展屏？" : "如何切到\(receiverName) 原来的桌面？")
                .font(.system(size: 18, weight: .semibold))

            HStack(spacing: 16) {
                GuideIcon(kind: .desktop)
                Text("把鼠标指针移到\(receiverName) 的屏幕上。")
            }
            HStack(spacing: 16) {
                GuideIcon(kind: .swipe(!returning))
                Text("在这台 Mac 的触控板上，") + Text(returning ? "四指一起向右滑。" : "四指一起向左滑。").bold()
            }
        }
        .font(.system(size: 16))
    }
}

private struct DisplayArrangement: View {
    @State private var openFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("调整屏幕位置").font(.system(size: 18, weight: .semibold))
            HStack(spacing: 16) {
                GuideIcon(kind: .arrangement)
                Text("点「排列」，按实际位置拖动屏幕图块。").font(.system(size: 15))
                Spacer(minLength: 0)
                Button(action: openSettings) {
                    Label("打开显示器设置", systemImage: "arrow.up.forward.square")
                        .font(.system(size: 14, weight: .medium))
                        .padding(.vertical, 7)
                        .padding(.horizontal, 12)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.075)))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.black.opacity(0.14)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(OptionStyle())
                .fixedSize()
                .alert(isPresented: $openFailed) {
                    Alert(title: Text("无法打开显示器设置"),
                          message: Text("请从苹果菜单打开系统设置，选择「显示器」后点「排列」。"))
                }
            }
        }
    }

    private func openSettings() {
        let legacy = "com.apple.preference.displays"
        let panes: [String]
        if #available(macOS 13, *) {
            panes = ["com.apple.Displays-Settings.extension", legacy]
        } else {
            panes = [legacy]
        }
        for pane in panes {
            if let url = URL(string: "x-apple.systempreferences:" + pane),
               NSWorkspace.shared.open(url) { return }
        }
        openFailed = true
    }
}

private struct SpeakerControls: View {
    @ObservedObject var mixer: SpeakerMixer
    @State private var calibration = false

    var body: some View {
        if !mixer.routes.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Divider()
                HStack {
                    Text("扬声器").font(.system(size: 18, weight: .semibold))
                    Spacer()
                    Button(action: mixer.toggleMute) {
                        Label(mixer.gain == 0 ? "主机已静音" : "主机音量 \(Int((mixer.gain * 100).rounded()))%",
                              systemImage: mixer.gain == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }
                    .buttonStyle(PlainButtonStyle()).foregroundColor(.secondary)
                    .help("切换主机静音")
                }
                ForEach(mixer.routes) { row in
                    HStack(spacing: 12) {
                        Image(systemName: row.symbol).font(.system(size: 19)).frame(width: 30)
                        Text(row.name).font(.system(size: 16, weight: .medium))
                            .lineLimit(1).truncationMode(.middle).frame(width: 150, alignment: .leading)
                        Slider(value: Binding(get: { row.limit }, set: { mixer.adjust(row.id, limit: $0) }), in: 0...1)
                            .accessibilityLabel(Text(row.name + "最大音量"))
                            .disabled(!row.enabled)
                        Text("\(Int((row.limit * 100).rounded()))%")
                            .font(.system(size: 15, weight: .medium))
                            .frame(width: 48, alignment: .trailing)
                        Toggle(row.name, isOn: Binding(get: { row.enabled }, set: { _ in mixer.toggle(row.id) }))
                            .labelsHidden().toggleStyle(SwitchToggleStyle(tint: selectionBlue))
                    }.frame(height: 37)
                }
                HStack {
                    Text(mixer.notice.isEmpty ? "滑块设置各自的最大音量，音量键统一调节。" : mixer.notice)
                        .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("校准延迟") { calibration = true }
                        .buttonStyle(PlainButtonStyle()).foregroundColor(.accentColor)
                        .disabled(mixer.routes.filter(\.enabled).count < 2)
                        .popover(isPresented: $calibration) { SpeakerCalibrationView(mixer: mixer) }
                }.font(.system(size: 13))
            }
        }
    }
}

private struct SpeakerCalibrationView: View {
    @ObservedObject var mixer: SpeakerMixer
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("校准播放延迟").font(.headline)
            Text("自动校准会短暂替换当前声音，依次播放测试音。麦克风只在本机测量，不保存录音。")
                .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(mixer.measuring ? "停止校准" : "自动校准") {
                    if mixer.measuring { mixer.cancelCalibration() } else { mixer.calibrate() }
                }
                Text(mixer.result).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Text("若听到回声，将先响的扬声器向右调，让它晚一点播放。")
                .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(mixer.routes.filter(\.enabled)) { row in
                HStack {
                    Text(row.name).lineLimit(1).frame(width: 116, alignment: .leading)
                    Slider(value: Binding(get: { row.delay }, set: { mixer.adjust(row.id, delay: $0) }),
                           in: -25...25, step: 0.5).accessibilityLabel(Text(row.name + "播放延迟"))
                    Text(String(format: "%+.1f ms", row.delay)).frame(width: 72)
                }
            }
            Button("重置微调") {
                for row in mixer.routes where row.enabled { mixer.adjust(row.id, delay: 0) }
            }
        }.padding(20).frame(width: 450)
            .onDisappear { mixer.cancelCalibration() }
    }
}
