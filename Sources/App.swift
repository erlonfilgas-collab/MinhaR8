import SwiftUI

@main
struct R8App: App {
    var body: some Scene { WindowGroup { Gallery() } }
}

struct Gallery: View {
    @StateObject private var camera = Camera()

    var body: some View {
        NavigationStack {
            VStack {
                TextField("Endereço da câmera (ex.: 192.168.1.2:8080)", text: camera.$address)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .padding(.horizontal)
                Label(camera.status, systemImage: camera.connected ? "wifi" : "wifi.slash")
                    .font(.footnote)
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 2)], spacing: 2) {
                        ForEach(camera.photos, id: \.self) { path in
                            Thumbnail(camera: camera, path: path)
                                .onTapGesture {
                                    guard !camera.downloading else { return }
                                    if camera.selected.remove(path) == nil { camera.selected.insert(path) }
                                }
                        }
                    }
                    if camera.hasMore {
                        Button("Mais fotos") { Task { try? await camera.loadPage() } }.padding()
                    }
                }
            }
            .navigationTitle("Minha R8")
            .toolbar {
                Button("Atualizar") { Task { await camera.reload() } }
                    .disabled(camera.downloading)
                Button("Baixar (\(camera.selected.count))") { Task { await camera.downloadSelected() } }
                    .disabled(camera.selected.isEmpty || camera.downloading)
            }
        }
        .task { await camera.monitor() }
    }
}

struct Thumbnail: View {
    let camera: Camera
    let path: String
    @State private var image: UIImage?
    @ObservedObject private var state: Camera

    init(camera: Camera, path: String) {
        self.camera = camera
        self.path = path
        state = camera
    }

    var body: some View {
        Color.gray.opacity(0.2)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
                else { Text((path as NSString).lastPathComponent).font(.caption2) }
            }
            .clipped()
            .contentShape(Rectangle())
            .overlay(alignment: .topTrailing) {
                if state.selected.contains(path) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.white, .blue).padding(4)
                }
            }
            .task(id: state.connected) {
                guard image == nil, state.connected, !state.downloading else { return }
                if let data = try? await camera.get(path + "?kind=thumbnail").0 {
                    image = UIImage(data: data)
                }
            }
    }
}
