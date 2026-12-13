import AppKit

@main
struct OurinNativeDialog {
    @MainActor static func main() {
        let pipe = FileHandle.standardInput
        var data = Data()
        do {
            while let part = try pipe.read(upToCount: 65537 - data.count), !part.isEmpty {
                data += part
                guard data.count <= 65536 else { exit(100) }
            }
            let item = try JSONDecoder().decode(WindowsDLLDialog.self, from: data)
            exit(100 + Int32(DLLDialogPresenter.show(item)))
        } catch {
            exit(100)
        }
    }
}
