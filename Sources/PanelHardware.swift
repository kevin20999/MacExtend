import SwiftUI

struct PanelKey: ButtonStyle {
    enum Kind { case normal, blue, pressed }
    var kind: Kind = .normal
    var height: CGFloat = 48
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        let down = configuration.isPressed || kind == .pressed
        let dark = scheme == .dark
        let face = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let normal = [Color(white: dark ? 0.33 : 1), Color(white: dark ? 0.21 : 0.91)]
        let colors = kind == .blue ? [Color(red:0.14,green:0.55,blue:1), Color(red:0.01,green:0.31,blue:0.92)] :
            kind == .pressed ? [Color.blue.opacity(0.22), Color.blue.opacity(0.09)] : normal
        return configuration.label
            .font(.system(size: height > 55 ? 20 : 16, weight: .semibold))
            .lineLimit(1).minimumScaleFactor(0.72).padding(.horizontal, 9)
            .frame(maxWidth: .infinity).frame(height: height - 3)
            .foregroundColor(kind == .blue ? .white : kind == .pressed ? .blue : .primary)
            .background(face.fill(LinearGradient(gradient: Gradient(colors: colors),startPoint:.top,endPoint:.bottom)))
            .overlay(face.strokeBorder(Color.white.opacity(dark ? 0.16 : 0.7),lineWidth: 1).padding(1))
            .overlay(face.strokeBorder(kind == .pressed ? Color.blue.opacity(0.55) : Color.black.opacity(0.22)))
            .background(face.fill(kind == .blue ? Color.blue : Color(white: dark ? 0.12 : 0.76)).offset(y: down ? 0 : 2))
            .shadow(color: Color.black.opacity(down ? 0.03 : 0.18),radius: down ? 1 : 3,y: down ? 0 : 3)
            .offset(y: down ? 2 : 0).contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.52).animation(.easeOut(duration: 0.11),value:down)
    }
}

struct PanelLaptop: View {
    var connected: Bool
    var locked: Bool
    var asleep: Bool
    var local: Bool
    var width: CGFloat
    var body: some View {
        let hue = local ? Color.purple : Color.blue
        let silver = Gradient(colors: [.gray,.white,.gray,Color(white:0.9),.gray])
        return ZStack(alignment: .bottom) {
            ZStack {
                LinearGradient(gradient: Gradient(colors:[.black,hue,Color(white:0.85)]),startPoint:.bottomLeading,endPoint:.topTrailing)
                ForEach(0..<3) { index in
                    Path { p in
                        let y = width * (0.06 + CGFloat(index)*0.11)
                        p.move(to: CGPoint(x:0,y:width*0.49))
                        p.addCurve(to: CGPoint(x:width*0.8,y:y),control1:CGPoint(x:width*0.45,y:width*0.38),control2:CGPoint(x:width*0.45,y:y))
                        p.addLine(to:CGPoint(x:width,y:width))
                        p.addLine(to:CGPoint(x:0,y:width))
                    }.fill(LinearGradient(gradient:Gradient(colors:[hue,.black]),startPoint:.topLeading,endPoint:.bottomTrailing))
                }
                Color.black.opacity(asleep ? 1 : locked ? 0.78 : connected ? 0 : 0.63)
                if locked { Image(systemName:"lock").font(.system(size:width*0.15,weight:.medium)).foregroundColor(.white).shadow(color:.white,radius:6) }
            }.frame(width:width*0.78,height:width*0.49)
            .clipShape(RoundedRectangle(cornerRadius:5))
            .overlay(RoundedRectangle(cornerRadius:5).strokeBorder(Color.black,lineWidth:width*0.019))
            .overlay(RoundedRectangle(cornerRadius:5).stroke(Color.gray,lineWidth:1))
            .padding(.bottom,width*0.055)
            Path { p in
                p.move(to:CGPoint(x:0,y:width*0.05))
                p.addLine(to:CGPoint(x:width*0.11,y:0))
                p.addLine(to:CGPoint(x:width*0.89,y:0))
                p.addLine(to:CGPoint(x:width,y:width*0.05))
                p.closeSubpath()
            }.fill(Color(white:0.64)).frame(height:width*0.05)
            .overlay(RoundedRectangle(cornerRadius:1).fill(Color(white:0.18)).frame(width:width*0.69,height:width*0.019).offset(y:-width*0.009))
            .padding(.bottom,width*0.018)
            Capsule().fill(LinearGradient(gradient:silver,startPoint:.leading,endPoint:.trailing))
                .frame(height:width*0.022).shadow(color:.black.opacity(0.4),radius:2,y:2)
        }.frame(width:width).accessibilityHidden(true)
    }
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
