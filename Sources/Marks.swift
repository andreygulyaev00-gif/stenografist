import SwiftUI

enum StationMark: String, CaseIterable {
    case lines = "Строки"
    case air = "Эфир"
    case type = "Литера"
    case tape = "Лента"

    static let preferenceKey = "sidebarMark"
    var note: String {
        switch self {
        case .lines: return "Две дорожки складываются в «С»"
        case .air: return "Радиоволны и студийный микрофон"
        case .type: return "Монограмма «СТ» в печатной форме"
        case .tape: return "Две катушки и общая лента"
        }
    }

    // One ink, built on a 32-unit square. Counters are cut out, not overpainted.
    var drawing: Path {
        var p = Path()
        func polygon(_ v: [(CGFloat,CGFloat)]) {
            p.move(to:CGPoint(x:v[0].0,y:v[0].1))
            for (x,y) in v.dropFirst() { p.addLine(to:CGPoint(x:x,y:y)) }
            p.closeSubpath()
        }
        func dot(_ x: CGFloat,_ y: CGFloat,_ r: CGFloat) {
            p.addEllipse(in:CGRect(x:x-r,y:y-r,width:r*2,height:r*2))
        }
        switch self {
        case .lines:
            // Concentric letterforms, clipped like the end of a tape.
            for (r,tip) in [(CGFloat(15),CGFloat(32)), (8.75,28)] {
                let t: CGFloat = 4.25
                p.move(to:CGPoint(x:tip,y:16-r))
                p.addLine(to:CGPoint(x:16,y:16-r))
                p.addArc(center:CGPoint(x:16,y:16),radius:r,startAngle:.degrees(-90),endAngle:.degrees(-270),clockwise:true)
                p.addLine(to:CGPoint(x:tip,y:16+r))
                p.addLine(to:CGPoint(x:tip-4.25,y:16+r-t))
                p.addLine(to:CGPoint(x:16,y:16+r-t))
                p.addArc(center:CGPoint(x:16,y:16),radius:r-t,startAngle:.degrees(90),endAngle:.degrees(270),clockwise:false)
                p.addLine(to:CGPoint(x:tip-4.25,y:16-r+t))
                p.closeSubpath()
            }
            p.addRoundedRect(in:CGRect(x:13.6,y:13.6,width:17.4,height:4.8),cornerSize:CGSize(width:2.4,height:2.4))
        case .air:
            let center = CGPoint(x:16,y:12)
            for radius in [CGFloat(9.2),14.1] {
                for a in [-44.0,136.0] {
                    var arc = Path()
                    arc.addArc(center:center,radius:radius,startAngle:.degrees(a),endAngle:.degrees(a+88),clockwise:false)
                    p.addPath(arc.strokedPath(StrokeStyle(lineWidth:3.3,lineCap:.butt)))
                }
            }
            p.addRoundedRect(in:CGRect(x:11.5,y:2,width:9,height:17),cornerSize:CGSize(width:4.5,height:4.5))
            polygon([(14.5,20.7),(17.5,20.7),(19.8,27),(25,27),(25,30.5),(7,30.5),(7,27),(12.2,27)])
        case .type:
            polygon([(6,2),(32,2),(26,30),(0,30)])
            var letters = Path()
            letters.move(to:CGPoint(x:23.5,y:7))
            letters.addLine(to:CGPoint(x:15,y:7))
            letters.addArc(center:CGPoint(x:15,y:16),radius:9,startAngle:.degrees(-90),endAngle:.degrees(-270),clockwise:true)
            letters.addLine(to:CGPoint(x:17,y:25))
            letters.addLine(to:CGPoint(x:17,y:21.5))
            letters.addLine(to:CGPoint(x:15,y:21.5))
            letters.addArc(center:CGPoint(x:15,y:16),radius:5.5,startAngle:.degrees(90),endAngle:.degrees(270),clockwise:false)
            letters.addLine(to:CGPoint(x:23.5,y:10.5))
            letters.closeSubpath()
            p.addPath(letters, transform:CGAffineTransform(a:1,b:0,c:-0.215,d:1,tx:3.44,ty:0))
            polygon([(15,12.5),(26.3,12.5),(25.55,16),(22,16),(20.1,25),(16.4,25),(18.3,16),(14.25,16)])
        case .tape:
            for x in [CGFloat(8),24] { dot(x,12,7.3); dot(x,12,3.2) }
            polygon([(0.6,21.5),(31.4,21.5),(27.5,25.5),(4.5,25.5)])
        }
        return p
    }
}

struct BrandMark: View {
    let mark: StationMark
    var size: CGFloat = 28
    var body: some View {
        mark.drawing.applying(CGAffineTransform(scaleX:size/32,y:size/32))
            .fill(Print.red,style:FillStyle(eoFill:true))
            .frame(width:size,height:size).accessibilityHidden(true)
    }
}

struct Wordmark: View {
    let mark: StationMark
    var body: some View {
        HStack(spacing:8) {
            BrandMark(mark:mark)
            Text("СТЕНОГРАФИСТ").font(.custom("AvenirNextCondensed-Heavy",size:26))
                .tracking(-0.45).lineLimit(1).minimumScaleFactor(0.76)
        }.foregroundStyle(Print.ink).frame(width:204,height:36)
    }
}

struct BrandChooser: View {
    @AppStorage(StationMark.preferenceKey) var choice: StationMark = .lines
    @State private var choosing = false
    var body: some View {
        Button { choosing = true } label: { Wordmark(mark:choice).contentShape(Rectangle()) }
            .buttonStyle(PressMark())
            .accessibilityLabel("Стенографист. Выбрать знак")
            .help("Выбрать знак «Стенографиста»")
            .popover(isPresented:$choosing,arrowEdge:.trailing) {
                VStack(alignment:.leading,spacing:9) {
                    Text("Знак в шапке").font(Print.title(22))
                    Rule(heavy:true)
                    ForEach(StationMark.allCases,id:\.self) { mark in
                        Button { choice = mark; choosing = false } label: {
                            HStack(spacing:14) {
                                BrandMark(mark:mark,size:34)
                                VStack(alignment:.leading,spacing:2) {
                                    Text(mark.rawValue).font(Print.label(15))
                                    Text(mark.note).font(.system(size:12)).foregroundStyle(Print.faded)
                                }
                                Spacer()
                                if mark == choice { Image(systemName:"checkmark").foregroundStyle(Print.red) }
                            }.padding(.horizontal,9).frame(height:54)
                                .background(mark == choice ? Print.side : .clear,in:RoundedRectangle(cornerRadius:4))
                                .contentShape(Rectangle())
                        }.buttonStyle(PressMark()).accessibilityAddTraits(mark == choice ? .isSelected : [])
                    }
                }.frame(width:335).padding(18).background(Print.paper).foregroundStyle(Print.ink)
            }
    }
}

private struct PressMark: ButtonStyle {
    func makeBody(configuration:Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
    }
}
