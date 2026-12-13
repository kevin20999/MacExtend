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
            Text(title).fontWeight(.medium).frame(width: 88, alignment: .leading)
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
        .font(.system(size: 20))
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
    private var mode: ConnectionUse { app.selectedConnectionUse }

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
            .padding(.top, 35)
            .padding(.bottom, 32)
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
                let routes = device.routes(in: app.nearbyChoices)
                HStack(spacing: 0) {
                    Text("连接方式").frame(width: 88, alignment: .leading)
                    Picker("连接方式", selection: Binding(get: { app.linkPreference }, set: app.selectLink)) {
                        ForEach([LinkMode.automatic] + LinkMode.priority, id: \.self) { link in
                            Text(link.label).tag(link)
                                .disabled(link != .automatic && !routes.contains { $0.mode == link })
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(locked && !app.connected)
                }
                .font(.system(size: 16, weight: .medium))
                .padding(.top, 13)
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
                VStack(spacing: 0) {
                    modeRow(.display)
                    modeRow(.combined)
                }
                .padding(.top, 8)
                .frame(maxHeight: .infinity)
            }
            Text(app.linkNotice ?? app.status)
                .font(.system(size: 14))
                .lineLimit(2)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 40)
            hostActions
        }
    }

    private func hint(_ use: ConnectionUse) -> String {
        if !app.supports(use), app.selectedReceiver?.mode == .localNetwork || app.useDirectCode {
            return "需要已配对的 Wi-Fi 或有线直连"
        }
        if !app.supports(use), app.selectedReceiver != nil { return "请更新接收端" }
        let active = app.connected && use == mode
        switch use {
        case .display: return active ? "可将窗口拖到扩展屏" : "把另一台 Mac 当副屏"
        case .combined:
            if active && !app.hasControlSpace {
                return app.sharedInputRequested ? "按 ⌃⌥Esc 返回扩展桌面" : "点下方按钮切换桌面"
            }
            return active && app.sharedInputRequested ? "反向横滑返回扩展桌面" : "在扩展屏上四指横滑"
        }
    }

    private func modeRow(_ use: ConnectionUse) -> some View {
        let selected = mode == use
        let disabled = locked || !app.supports(use)
        return Button(action: { app.chooseMode(use) }) {
            HStack(spacing: 0) {
                Image(systemName: use.symbol)
                    .font(.system(size: 29))
                    .scaleEffect(x: use == .display ? -1 : 1, y: 1)
                    .overlay(Group {
                        if use == .combined {
                            Image(systemName: "cursorarrow").font(.system(size: 12)).offset(y: -3)
                        }
                    })
                    .foregroundColor(selected ? selectionBlue : .primary)
                    .frame(width: 62)
                    .padding(.trailing, 18)
                Text(use.title)
                    .font(.system(size: 24, weight: .semibold))
                    .frame(width: 186, alignment: .leading)
                Text(hint(use))
                    .font(.system(size: 19))
                    .foregroundColor(Color.primary.opacity(0.73))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                Spacer(minLength: 4)
                Circle()
                    .fill(selected ? Color.white : .clear)
                    .overlay(Circle().strokeBorder(selected ? selectionBlue : Color.secondary,
                                                  lineWidth: selected ? 6 : 2))
                    .frame(width: 24, height: 24)
                    .padding(.trailing, 11)
                    .accessibilityHidden(true)
            }
            .foregroundColor(.primary)
            .frame(maxWidth: .infinity, minHeight: 78, maxHeight: .infinity)
            .overlay(Color.primary.opacity(0.11).frame(height: 1), alignment: .bottom)
            .contentShape(Rectangle())
            .opacity(disabled && !selected ? 0.72 : 1)
        }
        .buttonStyle(OptionStyle())
        .disabled(disabled)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var switchTitle: String {
        return app.sharedInputRequested ? "返回扩展桌面" : "切到接收端桌面"
    }

    private var hostActions: some View {
        HStack(spacing: 14) {
            if app.host != nil {
                let canSwitch = app.connected && app.host?.canShareInput == true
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
