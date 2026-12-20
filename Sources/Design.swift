import AppKit
import SwiftUI

enum Print {
    static let paper = Color(red:0.985,green:0.963,blue:0.908)
    static let side = Color(red:0.997,green:0.913,blue:0.767)
    static let ink = Color(red:0.147,green:0.139,blue:0.124)
    static let faded = Color(red:0.4,green:0.374,blue:0.327)
    static let red = Color(red:0.822,green:0.192,blue:0.069)
    static let line = ink.opacity(0.21)
    static func title(_ n: CGFloat) -> Font { .custom("AvenirNextCondensed-Bold",size:n) }
    static func mono(_ n: CGFloat) -> Font { .custom("Menlo",size:n) }
    static func label(_ n: CGFloat) -> Font { .system(size:n,weight:.semibold) }
    static let radio: NSImage? = Bundle.main.url(forResource:"Radio",withExtension:"png").flatMap(NSImage.init(contentsOf:))
}

struct Rule: View {
    var heavy = false
    var body: some View { Rectangle().fill(heavy ? Print.ink : Print.line).frame(height:heavy ? 2 : 1) }
}

struct Press: ButtonStyle {
    enum Tone { case ink, red, line, plain, light }
    var tone: Tone = .line
    var large = false
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration:Configuration) -> some View {
        let solid = tone == .ink || tone == .red
        let fill = tone == .ink ? Print.ink : tone == .red ? Print.red : Color.clear
        let text = solid ? Color.white : tone == .light ? Print.paper : Print.ink
        configuration.label
            .font(Print.label(large ? 15 : 13))
            .lineLimit(1)
            .foregroundStyle(text)
            .padding(.horizontal,tone == .plain ? 3 : large ? 19 : 12)
            .frame(height:large ? 46 : 33)
            .background(fill,in:RoundedRectangle(cornerRadius:5))
            .overlay {
                if tone == .line || tone == .light {
                    RoundedRectangle(cornerRadius:5).strokeBorder(text.opacity(0.38))
                }
            }
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.62 : 1) : 0.42)
    }
}

struct Sidebar: View {
    @ObservedObject var model: Studio
    @State private var hovered: Page?
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            VStack(alignment:.leading,spacing:0) {
                BrandChooser()
                Rule(heavy:true).padding(.top,13)
            }.padding(.horizontal,21).padding(.top,47)
            VStack(spacing:4) {
                ForEach([Page.recorder,.dictation,.files,.voice,.history],id:\.self) { item in
                    let selected = item == model.page
                    Button { model.show(item) } label: {
                        HStack(spacing:12) {
                            Image(systemName:item.symbol).font(.system(size:16)).frame(width:23)
                            Text(item.rawValue).font(.system(size:16,weight:.semibold))
                            Spacer()
                            if item == .history && !model.history.isEmpty {
                                Text("\(model.history.count)").font(Print.mono(12))
                            }
                        }
                        .padding(.horizontal,14).frame(height:44)
                        .foregroundStyle(selected ? .white : Print.ink)
                        .background(selected ? Print.red : Print.ink.opacity(hovered == item ? 0.07 : 0),in:RoundedRectangle(cornerRadius:4))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .onHover { inside in hovered = inside ? item : nil }
                    .disabled(model.busy)
                }
            }.padding(.horizontal,15).padding(.top,20)
            Spacer(minLength:0)
            if let image = Print.radio {
                GeometryReader { geo in
                    Image(nsImage:image).resizable().aspectRatio(contentMode:.fit)
                        .frame(width:geo.size.width,height:geo.size.width*1.5)
                        .mask(LinearGradient(stops:[.init(color:.clear,location:0),.init(color:.black,location:0.16)],startPoint:.top,endPoint:.bottom))
                        .frame(width:geo.size.width,height:geo.size.height,alignment:.bottom)
                        .clipped()
                }.frame(maxHeight:370).accessibilityHidden(true)
            }
        }
        .frame(width:246)
        .background(Print.side)
        .overlay(alignment:.trailing) { Rectangle().fill(Print.ink).frame(width:1) }
    }
}

struct Top: View {
    let title: String
    @State private var info = false
    var body: some View {
        HStack {
            Text(title).font(Print.title(35)).lineLimit(1).truncationMode(.middle).help(title)
            Spacer()
            Button { info.toggle() } label: {
                Label("На этом Mac",systemImage:"lock.fill").font(Print.label(12)).foregroundStyle(Print.faded)
            }.buttonStyle(.plain).fixedSize()
                .popover(isPresented:$info) {
                    VStack(alignment:.leading,spacing:12) {
                        Text("Локальная обработка").font(.headline)
                        Text("GigaAM v4 распознаёт русскую речь на этом Mac. Для озвучки можно отдельно установить Silero v4 для некоммерческого использования.")
                        Text("Диктовка не попадает в архив. Остальные записи хранятся до удаления. При созвоне записывается звук всех других приложений, включая уведомления.")
                        Text("⌘R   Начать или остановить запись\n⌘5   Настроить диктовку\n⌘O   Открыть файл\n⌘S   Сохранить результат").lineSpacing(5)
                    }.padding(20).frame(width:320).fixedSize(horizontal:false,vertical:true)
                }
        }.frame(height:46)
    }
}

struct Counter: View {
    let mic: Double
    let system: Double?
    func row(_ name:String,_ value:Double) -> some View {
        HStack(spacing:12) {
            Text(name).font(Print.mono(11)).frame(width:66,alignment:.leading)
            GeometryReader { geo in
                Canvas { context,size in
                    let step = size.width/38
                    for i in 0..<38 {
                        let color:Color = i < 29 ? Print.side : i < 34 ? .orange : .red
                        let lit = Double(i)/38 < value
                        let bar = CGRect(x:CGFloat(i)*step,y:0,width:max(1,step-2),height:size.height)
                        context.fill(Path(bar),with:.color(color.opacity(lit ? 1 : 0.21)))
                    }
                }
            }.frame(height:system == nil ? 14 : 9)
        }
    }
    var body: some View {
        VStack(spacing:5) {
            HStack(spacing:0) {
                Text("дБ").frame(width:78,alignment:.leading)
                ForEach(["−56","−44","−32","−20","−6"],id:\.self) { n in
                    Text(n)
                    if n != "−6" { Spacer(minLength:0) }
                }
            }.font(Print.mono(10)).foregroundStyle(Print.side.opacity(0.72))
            row("Микрофон",mic)
            if let system { row("Звук Mac",system) }
        }.foregroundStyle(Print.paper)
    }
}

struct Deck: View {
    @ObservedObject var model:Studio
    var callHint: String {
        if model.phase == .live {
            let mine = model.micMuted ? "Мой голос не записывается." : "Микрофон пишется даже при отключении в звонке."
            let remote = model.heardSystem ? "Звук Mac обнаружен." : "Жду звук Mac."
            return mine + " " + remote
        }
        return "Запишутся микрофон и звук всех приложений. Предупреди участников, отключи уведомления и надень наушники, чтобы избежать эха."
    }
    var body: some View {
        let live = model.phase == .live
        VStack(spacing:17) {
            HStack(spacing:14) {
                HStack(spacing:0) {
                    ForEach([Kind.note,.call],id:\.self) { item in
                        let selected = model.kind == item
                        Button { model.kind = item } label: {
                            Label(item.rawValue,systemImage:item.symbol).font(Print.label(14))
                                .frame(width:133,height:37)
                                .foregroundStyle(selected ? Print.paper : Print.ink)
                                .background(selected ? Print.ink : .clear)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }.clipShape(RoundedRectangle(cornerRadius:4))
                    .overlay(RoundedRectangle(cornerRadius:4).strokeBorder(Print.ink))
                    .disabled(model.busy)
                Spacer(minLength:0)
                if live && model.kind == .call {
                    Button(action:model.toggleMute) {
                        Label(model.micMuted ? "Включить мой голос" : "Не записывать меня",systemImage:model.micMuted ? "mic.fill" : "mic.slash")
                    }.buttonStyle(Press(tone:model.micMuted ? .red : .line))
                        .help("Влияет только на запись в Стенографисте")
                } else {
                    Text(model.kind == .call ? "Микрофон и звук Mac" : "Только микрофон")
                        .font(.system(size:13,weight:.medium)).foregroundStyle(Print.faded)
                }
            }
            VStack(spacing:17) {
                HStack(spacing:18) {
                    VStack(alignment:.leading,spacing:4) {
                        HStack(spacing:7) {
                            Circle().fill(live ? Color(red:1,green:0.28,blue:0.12) : Print.side.opacity(0.65)).frame(width:8,height:8)
                            Text(model.phase == .draining ? "Завершение" : model.phase.rawValue)
                                .font(Print.label(11)).tracking(0.5).textCase(.uppercase)
                        }
                        Text(clock(model.elapsed)).font(Print.mono(33)).tracking(-1.5).fixedSize()
                    }.foregroundStyle(Print.paper).frame(width:155,alignment:.leading)
                    Rectangle().fill(Print.side.opacity(0.3)).frame(width:1,height:54)
                    Counter(mic:model.levels[.mic] ?? 0,system:model.kind == .call ? model.levels[.system] ?? 0 : nil)
                }
                Button { live ? model.stop() : model.start() } label: {
                    HStack(spacing:10) {
                        Image(systemName:live ? "stop.fill" : "circle.fill").font(.system(size:13))
                        Text(live ? "Остановить запись" : "Начать запись")
                        Spacer()
                        Text("⌘R").font(Print.mono(13)).opacity(0.85)
                    }.frame(maxWidth:.infinity)
                }.buttonStyle(Press(tone:.red,large:true))
                    .disabled(model.busy && !live)
            }.padding(.horizontal,22).padding(.vertical,20).background(Print.ink,in:RoundedRectangle(cornerRadius:8))
            if model.kind == .call {
                Text(callHint)
                    .font(.system(size:13)).lineSpacing(2).foregroundStyle(Print.faded)
                    .frame(maxWidth:.infinity,alignment:.leading).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
}
