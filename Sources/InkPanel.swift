import AppKit
import SwiftUI

final class InkPreferences: ObservableObject {
    private static let key = "Ink.Quality.v1"
    @Published private(set) var quality: InkQuality
    @Published var landscape = UserDefaults.standard.object(forKey: "Ink.Clockwise") as? Bool ?? true
    @Published var connected = false
    @Published var warning: String?
    var apply: ((InkQuality) -> Bool)?

    init() {
        quality = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(InkQuality.self, from: $0) } ?? InkQuality()
    }

    func set(_ value: InkQuality) {
        guard value != quality else { return }
        guard apply?(value) != false else {
            warning = "当前缩放不可用，已保留原设置。"
            return
        }
        warning = nil
        quality = value
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    func binding<T>(_ key: WritableKeyPath<InkQuality, T>) -> Binding<T> {
        Binding(get: { self.quality[keyPath: key] }, set: { newValue in
            var copy = self.quality
            copy[keyPath: key] = newValue
            self.set(copy)
        })
    }
}

struct InkPanel: View {
    @ObservedObject var settings: InkPreferences

    private func row(_ title: String, _ path: WritableKeyPath<InkQuality, Double>) -> some View {
        HStack(spacing: 14) {
            Text(title).frame(width: 76, alignment: .leading)
            Slider(value: settings.binding(path), in: 0...100, step: 1)
                .accessibilityLabel(Text(title))
            Text(String(Int(settings.quality[keyPath: path])))
                .font(.system(.body, design: .monospaced)).foregroundColor(.secondary).frame(width: 30, alignment: .trailing)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(spacing: 10) {
                Image(systemName: "display").font(.title2).foregroundColor(.accentColor)
                Text("BOOX Tab 10C Pro").font(.headline)
                Spacer()
                Circle().fill(settings.connected ? Color.green : Color.secondary).frame(width: 7, height: 7)
                Text(settings.connected ? "USB 已连接" : "未连接").font(.callout).foregroundColor(.secondary)
            }
            Picker("显示模式", selection: settings.binding(\.mode)) {
                ForEach(InkMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                Text("桌面缩放")
                Spacer()
                Picker("桌面缩放", selection: settings.binding(\.scale)) {
                    ForEach(InkScale.allCases, id: \.self) { scale in
                        let size = scale.dimensions(landscape: settings.landscape)
                        Text("\(scale == .native ? "原生" : scale == .medium ? "适中" : "大字")   \(Int(size.width)) × \(Int(size.height))").tag(scale)
                    }
                }.labelsHidden().frame(width: 220)
            }
            Divider()
            VStack(spacing: 12) {
                row("对比度", \.tuning.contrast)
                row("文字增强", \.tuning.text)
                row("色彩饱和度", \.tuning.saturation).disabled(settings.quality.mode == .reading)
                row("背景净化", \.tuning.paper)
                row("锐化程度", \.tuning.sharpness)
            }
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("自动高清刷新")
                    Text("滚动停止后补发高清画面").font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Toggle("自动高清刷新", isOn: settings.binding(\.refine)).toggleStyle(.switch).labelsHidden()
            }
            HStack {
                Text(settings.warning ?? (settings.connected ? "实时预览 · 自动保存" : "连接文石后生效"))
                    .font(.caption).foregroundColor(settings.warning == nil ? .secondary : .orange)
                Spacer()
                Button("恢复默认") { settings.set(InkQuality()) }
            }
        }.padding(22).frame(width: 426)
    }
}
