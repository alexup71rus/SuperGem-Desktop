import Darwin
import Foundation

// Keep reads anchored to the directory that was opened, even if a Finder
// rename or a symlink replacement happens during an import or a reload.
final class SkillFolderFiles {
    enum Kind { case file, directory, unsupported }

    let url: URL
    private let descriptor: Int32
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    convenience init(_ url: URL) throws {
        try self.init(url, descriptor: open(url.path, Self.directoryFlags))
    }

    private init(_ url: URL, descriptor: Int32) throws {
        guard descriptor >= 0 else {
            throw SuperGemError("Не удалось открыть папку «\(url.lastPathComponent)». Выберите обычную папку.")
        }
        self.url = url
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    func canonicalURL() throws -> URL {
        guard let path = realpath(url.path, nil) else { throw fileError(url.lastPathComponent) }
        defer { free(path) }
        let canonical = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        let reopened = try SkillFolderFiles(canonical)
        var originalInfo = stat()
        var reopenedInfo = stat()
        guard fstat(descriptor, &originalInfo) == 0, fstat(reopened.descriptor, &reopenedInfo) == 0,
              originalInfo.st_dev == reopenedInfo.st_dev, originalInfo.st_ino == reopenedInfo.st_ino else {
            throw fileError(url.lastPathComponent)
        }
        return canonical
    }

    func folder(_ name: String) throws -> SkillFolderFiles {
        try checkComponent(name)
        return try SkillFolderFiles(url.appending(path: name, directoryHint: .isDirectory),
                                    descriptor: openat(descriptor, name, Self.directoryFlags))
    }

    func createFolder(_ name: String, allowExisting: Bool = false) throws {
        try checkComponent(name)
        if mkdirat(descriptor, name, 0o700) != 0, !(allowExisting && errno == EEXIST) {
            throw SuperGemError("Не удалось создать папку «\(name)».")
        }
    }

    func kind(_ name: String) throws -> Kind? {
        try checkComponent(name)
        var info = stat()
        guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw fileError(name)
        }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .directory
        default: return .unsupported
        }
    }

    func names() throws -> [String] {
        let handle = openat(descriptor, ".", Self.directoryFlags)
        guard handle >= 0 else { throw fileError(url.lastPathComponent) }
        guard let directory = fdopendir(handle) else {
            close(handle)
            throw fileError(url.lastPathComponent)
        }
        defer { closedir(directory) }
        var result: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw fileError(url.lastPathComponent) }
                return result
            }
            let capacity = Int(entry.pointee.d_namlen) + 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) {
                    String(validatingUTF8: $0)
                }
            }
            guard let name, name != ".", name != ".." else { continue }
            result.append(name)
        }
    }

    func check(_ name: String, limit: Int) throws {
        let handle = try openFile(name, limit: limit)
        close(handle)
    }

    func read(_ name: String, limit: Int) throws -> Data {
        let handle = try openFile(name, limit: limit)
        defer { close(handle) }
        var bytes = [UInt8](repeating: 0, count: 16 * 1024)
        var data = Data()
        while true {
            let count = bytes.withUnsafeMutableBytes { Darwin.read(handle, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0, errno == EINTR { continue }
            guard count > 0, data.count + count <= limit else { throw fileError(name) }
            data.append(contentsOf: bytes[..<count])
        }
        guard !data.isEmpty else { throw fileError(name) }
        return data
    }

    func readText(_ name: String, limit: Int) throws -> String {
        guard let text = String(data: try read(name, limit: limit), encoding: .utf8) else {
            throw SuperGemError("Файл «\(name)» должен быть в кодировке UTF-8.")
        }
        return text
    }

    func writeNew(_ data: Data, named name: String) throws {
        try checkComponent(name)
        let handle = openat(descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard handle >= 0 else { throw fileError(name) }
        defer { close(handle) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(handle, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw fileError(name) }
                offset += written
            }
        }
        guard fsync(handle) == 0 else { throw fileError(name) }
    }

    func move(_ name: String, to destination: SkillFolderFiles, as target: String) throws {
        try checkComponent(name)
        try checkComponent(target)
        guard renameatx_np(descriptor, name, destination.descriptor, target, UInt32(RENAME_EXCL)) == 0 else {
            throw SuperGemError("Не удалось сохранить «\(target)» в выбранной папке.")
        }
    }

    private func openFile(_ name: String, limit: Int) throws -> Int32 {
        try checkComponent(name)
        guard try kind(name) == .file else { throw fileError(name) }
        let handle = openat(descriptor, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard handle >= 0 else { throw fileError(name) }
        var info = stat()
        guard fstat(handle, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              (1...Int64(limit)).contains(info.st_size) else {
            close(handle)
            throw fileError(name)
        }
        return handle
    }

    private func checkComponent(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw fileError(name)
        }
    }

    private func fileError(_ name: String) -> SuperGemError {
        SuperGemError("«\(name)» — недоступный или неподдерживаемый файл навыка.")
    }
}
