import SwiftUI

struct MarkSheet: View {
    var body: some View {
        VStack(spacing:0) {
            HStack(alignment:.firstTextBaseline) {
                Text("ФИРМЕННЫЙ ЗНАК").font(.system(size:21,weight:.black)).tracking(0.6)
                Spacer()
                Text("СТЕНОГРАФИСТ   /   01—04").font(Print.mono(13)).tracking(0.6)
            }.padding(.bottom,12)
            Rule(heavy:true)
            ForEach(Array(StationMark.allCases.enumerated()),id:\.offset) { i,mark in
                HStack(spacing:21) {
                    Text(String(format:"%02d",i+1)).font(Print.mono(13)).foregroundStyle(Print.faded)
                    BrandMark(mark:mark,size:72)
                    VStack(alignment:.leading,spacing:5) {
                        Text(mark.rawValue).font(.system(size:21,weight:.bold))
                        Text(mark.note).font(.system(size:13)).foregroundStyle(Print.faded)
                    }
                    Spacer()
                    VStack(spacing:10) {
                        Wordmark(mark:mark)
                        Rule(heavy:true)
                    }.padding(.horizontal,18).frame(width:240,height:78).background(Print.side)
                }.frame(height:117)
                Rule()
            }
        }.foregroundStyle(Print.ink).padding(.horizontal,30).padding(.vertical,24)
            .frame(width:740).background(Print.paper)
    }
}

@main
struct Sheet {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let image = ImageRenderer(content:MarkSheet())
        image.scale = 1.5
        guard let cg = image.cgImage else { fatalError() }
        let url = URL(fileURLWithPath:".build/marks.png")
        try NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:])!.write(to:url)
    }
}
