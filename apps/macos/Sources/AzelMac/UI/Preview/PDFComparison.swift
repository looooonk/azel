import SwiftUI

struct PDFComparison: View {
    let before: Data?
    let after: Data?
    var body: some View {
        HStack(spacing: 1) {
            ForEach([false, true], id: \.self) { modified in
                VStack(alignment: .leading, spacing: 5) {
                    Text(modified ? "After" : "Before").font(DesktopFont.caption).foregroundStyle(.secondary)
                    if let data = modified ? after : before {
                        PDFPreview(source: .bytes(data))
                    } else { Text("No file").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
                }.frame(maxWidth: .infinity)
            }
        }
    }
}
