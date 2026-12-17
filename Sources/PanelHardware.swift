import SwiftUI

struct PanelKey: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        return configuration.label
            .font(.system(size: 17, weight: .semibold))
            .lineLimit(1).truncationMode(.middle).padding(.horizontal, 12)
            .frame(maxWidth: .infinity).frame(height: 54)
            .foregroundColor(.white)
            .background(shape.fill(LinearGradient(gradient: Gradient(colors:
                [Color(red:0.06,green:0.45,blue:0.97),Color(red:0.03,green:0.35,blue:0.87)]), startPoint:.top,endPoint:.bottom)))
            .overlay(shape.strokeBorder(Color.black.opacity(0.10)))
            .shadow(color: Color.blue.opacity(0.13), radius: 4, y: 2)
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.45)
            .contentShape(shape)
    }
}

struct PanelDevice: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let family: MacFamily
    let connected: Bool
    let locked: Bool
    let asleep: Bool
    let local: Bool

    // Geometry in points on the 146pt high artwork.
    private var panel: CGRect? {
        switch family {
        case .air: return CGRect(x:28,y:5,width:198,height:130)
        case .pro, .book: return CGRect(x:29,y:5,width:196,height:126)
        case .imac: return CGRect(x:14.5,y:6,width:183,height:88)
        default: return nil
        }
    }

    private var width: CGFloat {
        switch family {
        case .air, .pro, .book: return 254
        default: return 212
        }
    }

    private var symbol: String { locked ? "lock.fill" : "moon.fill" }

    var body: some View {
        ZStack {
            if let frame = DeviceArt.images[family.rawValue] {
                Image(nsImage: frame).resizable().interpolation(.high)
            } else {
                Image(systemName: family == .tower ? "macpro.gen3" : "desktopcomputer")
                    .font(.system(size:100,weight:.light)).foregroundColor(.secondary)
            }
            if let rect = panel {
                ZStack {
                    Color.black
                    HStack(spacing:0) {
                        ForEach(["Day", "Dusk"],id:\.self) { key in
                            if let image = DeviceArt.images[key] {
                                Image(nsImage:image).resizable().frame(width:rect.width,height:rect.height)
                            }
                        }
                    }
                    .offset(x: (local ? -1 : 1) * rect.width/2)
                    .animation(reduceMotion ? nil : .easeInOut(duration:0.28),value:local)
                    .opacity(asleep ? 0 : locked ? 0.32 : connected ? 1 : 0.7)
                    if locked { Image(systemName:symbol).font(.system(size:27)).foregroundColor(.white) }
                    if family == .pro || family == .air {
                        VStack { RoundedRectangle(cornerRadius:2).frame(width:27,height:5).foregroundColor(.black); Spacer() }
                    }
                }
                .frame(width:rect.width,height:rect.height)
                .clipShape(RoundedRectangle(cornerRadius:family == .imac ? 1 : 4))
                .position(x:rect.midX,y:rect.midY)
            } else if asleep || locked {
                Image(systemName:symbol).font(.system(size:22)).foregroundColor(.white)
                    .frame(width:45,height:45).background(Color.black.opacity(0.8)).clipShape(Circle())
            }
        }
        .frame(width:width,height:146)
        .shadow(color:Color.black.opacity(0.12),radius:5,y:5)
        .accessibilityHidden(true)
    }
}

private enum DeviceArt {
    static let images: [String:NSImage] = {
        var result = [String:NSImage]()
        for key in MacFamily.allCases.map(\.rawValue) + ["Day","Dusk"] {
            if let url = Bundle.main.url(forResource:key,withExtension:"png",subdirectory:"Devices") {
                result[key] = NSImage(contentsOf:url)
            }
        }
        return result
    }()
}

struct PanelFader: View {
    @Binding var value: Float
    var body: some View {
        Slider(value:$value,in:0...1).opacity(0.02).overlay(
            GeometryReader { g in
                let x = max(0,g.size.width-18)*CGFloat(value)
                ZStack(alignment:.leading) {
                    Capsule().fill(Color.gray.opacity(0.28)).frame(height:6)
                        .overlay(Capsule().stroke(Color.black.opacity(0.16)))
                    Capsule().fill(Color.blue).frame(width:x+9,height:6)
                    RoundedRectangle(cornerRadius:4)
                        .fill(LinearGradient(gradient:Gradient(colors:[.white,Color(white:0.76)]),startPoint:.top,endPoint:.bottom))
                        .frame(width:19,height:16)
                        .overlay(RoundedRectangle(cornerRadius:4).stroke(Color.gray))
                        .overlay(HStack(spacing:2) { ForEach(0..<3) { _ in Color.gray.frame(width:1,height:8) } })
                        .shadow(color:Color.black.opacity(0.24),radius:2,y:2).offset(x:x)
                }.frame(height:g.size.height)
            }.allowsHitTesting(false)
        )
    }
}
