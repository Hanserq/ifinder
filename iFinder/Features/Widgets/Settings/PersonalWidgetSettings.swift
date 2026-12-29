import AppKit
import ImageIO
import SwiftUI

struct WidgetSizePreview: View {
    @Environment(ExtensionCoordinator.self) private var extensions
    let kind: LauncherWidget
    @State private var span = 6
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(kind.title(in: extensions)).font(.headline)
            WidgetSample(kind: kind, span: span)
                .frame(width: 400 * CGFloat(span) / 12)
            Picker("Width", selection: $span) {
                ForEach([4, 6, 12], id: \.self) { width in
                    Text(WidgetLayout.widthLabel(width)).tag(width)
                }
            }.pickerStyle(.segmented)
        }.frame(width: 400, alignment: .leading).padding()
    }
}

struct PersonalWidgetSettings: View {
    let layout: WidgetLayout
    @AppStorage("widget.deadline") private var deadline = 0.0
    @AppStorage("widget.deadlineTitle") private var title = ""
    @AppStorage("widget.habitTitle") private var habit = ""
    @AppStorage("widget.photoThumbnail") private var photo = Data()
    @State private var error = false

    var body: some View {
        Section {
            if layout.index(of: .native(.countdown)) != nil {
                TextField("Countdown", text: $title)
                DatePicker("Date", selection: Binding(
                    get: { deadline > 0 ? Date(timeIntervalSince1970: deadline) : Date() },
                    set: { deadline = $0.timeIntervalSince1970 }), displayedComponents: [.date])
            }
            if layout.index(of: .native(.habit)) != nil {
                TextField("Habit", text: $habit)
            }
            if layout.index(of: .native(.photo)) != nil {
                HStack {
                    Button("Choose Photo…", action: choosePhoto)
                    if !photo.isEmpty { Button("Remove") { photo = Data() } }
                    if error { Text("Couldn’t load photo").foregroundStyle(.secondary) }
                }
            }
            if layout.index(of: .native(.shortcuts)) != nil {
                Text("Select a shortcut in the widget’s Actions menu.").foregroundStyle(.secondary)
            }
        }
    }

    private func choosePhoto() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            if let data = await Self.thumbnail(url) { photo = data; error = false } else { error = true }
        }
    }

    // Keep only a tiny, re-encoded preview, never the original file path or EXIF.
    @concurrent private static func thumbnail(_ url: URL) async -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceThumbnailMaxPixelSize: 480,
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true
            ] as CFDictionary)
        else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination), data.length <= 256 * 1024 else { return nil }
        return data as Data
    }
}
