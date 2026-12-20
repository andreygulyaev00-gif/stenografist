import AppKit
import SwiftUI

enum HUDStage { case start, live, wait, done, warning }

@MainActor
final class HUDReadout: ObservableObject {
    @Published var stage: HUDStage = .start
    @Published var level = 0.0
    @Published var seconds = 0
    @Published var title = ""
    @Published var footnote = ""
}

struct VoiceStrip: View {
    @ObservedObject var data: HUDReadout
    var body: some View {
        HStack(spacing:14) {
            ZStack {
                Circle().fill(data.stage == .done ? Print.side : Print.red)
                if data.stage == .start || data.stage == .wait {
                    ProgressView().controlSize(.small).colorScheme(.dark)
                } else {
                    Image(systemName:data.stage == .live ? "mic.fill" : data.stage == .done ? "checkmark" : "exclamationmark")
                        .foregroundStyle(data.stage == .done ? Print.ink : Color.white)
                        .font(.system(size:16,weight:.bold))
                }
            }.frame(width:32,height:32)
            VStack(alignment:.leading,spacing:4) {
                HStack(spacing:10) {
                    Text(data.title).font(Print.label(14)).lineLimit(2).fixedSize(horizontal:false, vertical:true)
                    if data.stage == .live {
                        HStack(spacing:2) {
                            ForEach(0..<15,id:\.self) { i in
                                Rectangle().fill(i < 12 ? Print.side : Print.red)
                                    .opacity(data.level * 15 > Double(i) ? 1 : 0.23)
                                    .frame(width:4,height:10)
                            }
                        }
                        Spacer(minLength:0)
                        Text(String(format:"%02d:%02d",data.seconds/60,data.seconds%60))
                            .font(Print.mono(13))
                    }
                }
                if !data.footnote.isEmpty {
                    Text(data.footnote).foregroundStyle(Print.side.opacity(0.9)).font(.system(size:12)).lineLimit(1)
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
        .foregroundStyle(Print.paper).padding(.horizontal,17)
        .frame(width:380,height:70)
        .background(Print.ink,in:RoundedRectangle(cornerRadius:10))
        .overlay(RoundedRectangle(cornerRadius:10).strokeBorder(Print.side.opacity(0.4)))
    }
}

@MainActor
final class VoiceHUD {
    private let data = HUDReadout()
    private let panel: NSPanel
    private var dismiss: Task<Void,Never>?

    init() {
        let view = VoiceStrip(data:data)
        panel = NSPanel(contentRect:NSRect(x:0,y:0,width:380,height:70),
                        styleMask:[.nonactivatingPanel,.borderless],backing:.buffered,defer:true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle,.transient]
        panel.contentView = NSHostingView(rootView:view)
    }

    private func display(_ state: HUDStage, _ title: String, _ detail: String = "") {
        dismiss?.cancel()
        data.stage = state
        data.title = title
        data.footnote = detail
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x:frame.midX-190,y:frame.minY+30))
        }
        panel.orderFrontRegardless()
    }

    func connecting() { display(.start,"Включаю микрофон…") }

    func recording(escape: Bool, gesture: VoiceGesture, shortcut: VoiceShortcut) {
        data.level = 0
        data.seconds = 0
        let end = shortcut == .fn ? "Отпусти Fn" : (gesture == .hold ? "Отпусти клавиши" : "Ещё раз " + shortcut.label)
        display(.live,"Диктовка",end + (escape ? "   ·   Esc — отмена" : ""))
    }

    func meter(level: Double, seconds: Int) { data.level = level; data.seconds = seconds }

    func finishing(cancelled: Bool) { display(.wait, cancelled ? "Отменяю…" : "Распознаю речь…") }

    func notice(_ message: String, warning: Bool = false) {
        display(warning ? .warning : .done,message)
        dismiss = Task { [weak self] in
            try? await Task.sleep(for:.milliseconds(warning ? 3800 : 2100))
            guard !Task.isCancelled else { return }
            self?.panel.orderOut(nil)
        }
    }
}
