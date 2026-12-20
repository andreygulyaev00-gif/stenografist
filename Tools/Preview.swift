import AppKit
import SwiftUI

// Render fixtures off screen. Do not query the user's archive or any audio device.
@main
struct Preview {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = Studio(store:Archive(scratch))
        var devices = VoiceDevices()
        let settingsName = "Preview-" + UUID().uuidString
        devices.preferences = UserDefaults(suiteName:settingsName)!
        defer { devices.preferences.removePersistentDomain(forName:settingsName) }
        devices.microphone = { .notDetermined }
        devices.accessibility = { false }
        let typing = VoiceTyping(devices:devices)
        func save(_ name: String, _ w: Int = 965, _ h: Int = 686) throws {
            let view = NSHostingView(rootView:Workspace(model:model).environmentObject(typing).environment(\.colorScheme,.light))
            let rect = NSRect(x:0,y:0,width:w,height:h)
            let window = NSWindow(contentRect:rect,styleMask:.borderless,backing:.buffered,defer:false)
            window.contentView = view
            view.frame = rect
            view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            RunLoop.main.run(until:Date().addingTimeInterval(0.1))
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in:rect) else { fatalError() }
            view.cacheDisplay(in:rect,to:bitmap)
            let url = URL(fileURLWithPath:".build/\(name).png")
            try bitmap.representation(using:.png,properties:[:])!.write(to:url)
        }
        try save("home")
        model.show(.dictation)
        try save("dictation-combo",870,625)
        typing.selectShortcut(.fn)
        try save("dictation")
        try save("dictation-small",870,625)
        let data = HUDReadout()
        data.stage = .live
        data.title = "Диктовка"
        data.footnote = "Отпусти Fn   ·   Esc — отмена"
        data.level = 0.62
        data.seconds = 8
        let strip = ImageRenderer(content:VoiceStrip(data:data))
        strip.scale = 2
        if let cg = strip.cgImage {
            try NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:])!
                .write(to:URL(fileURLWithPath:".build/strip.png"))
        }
        model.show(.recorder)
        model.kind = .call
        model.heardSystem = true
        try save("call",870,625)
        var item = Record(id:UUID(),title:"Планёрка редакции",kind:.call,date:Date(),duration:279,incomplete:false)
        item.lines = [
            Line(id:UUID(),track:.mic,start:1,end:3,text:"Доброе утро! Начнём с плана на эту неделю.",draft:false),
            Line(id:UUID(),track:.system,start:4,end:9,text:"Сценарий уже готов. К четвергу запишем первую передачу.",draft:false),
            Line(id:UUID(),track:.mic,start:10,end:15,text:"Хорошо, тогда в пятницу соберёмся и послушаем.",draft:false)]
        model.current = item
        model.history = [item]
        model.levels = [.mic:0.6,.system:0.78]
        model.elapsed = 45
        model.phase = .live
        try save("live")
        model.phase = .idle
        model.show(.history,record:item)
        try save("record")
        model.show(.voice)
        try save("voice")
        model.show(.history)
        try save("archive")
        model.show(.files)
        try save("import")
    }
}
