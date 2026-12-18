import Foundation
import IOSurface
import RenderKit
import Shared

// The sandboxed renderer. Its only entitlement is the App Sandbox itself:
// no network, no file access. It sees a file solely through the read-only
// descriptor the app passes in, and answers with inert data.

final class Session: NSObject, RendererXPC {
    private var docs: [Int: Document] = [:]
    private var nextID = 1
    private let lock = NSLock()
    private let work = DispatchQueue(label: "renderer.work", qos: .userInitiated, attributes: .concurrent)

    private func doc(_ id: Int) -> Document? {
        lock.lock()
        defer { lock.unlock() }
        return docs[id]
    }

    func closeAll() {
        lock.lock()
        let all = docs.values
        docs.removeAll()
        lock.unlock()
        all.forEach { $0.close() }
    }

    func open(_ file: FileHandle, name: String, reply: @escaping (Int, Data?, String?) -> Void) {
        work.async { [self] in
            do {
                let d = try Document(fd: dup(file.fileDescriptor), name: name)
                lock.lock()
                let id = nextID
                nextID += 1
                docs[id] = d
                lock.unlock()
                reply(id, try? JSONEncoder().encode(d.info), nil)
            } catch {
                reply(0, nil, "\(error)")
            }
        }
    }

    func openMember(_ doc: Int, name: String, reply: @escaping (Int, Data?, String?) -> Void) {
        guard let parent = self.doc(doc) else { return reply(0, nil, "The archive is no longer open") }
        work.async { [self] in
            do {
                let d = try parent.member(name)
                lock.lock()
                let id = nextID
                nextID += 1
                docs[id] = d
                lock.unlock()
                reply(id, try? JSONEncoder().encode(d.info), nil)
            } catch {
                reply(0, nil, "\(error)")
            }
        }
    }

    func close(_ doc: Int) {
        lock.lock()
        let d = docs.removeValue(forKey: doc)
        lock.unlock()
        d?.close()
    }

    func bytes(_ doc: Int, offset: Int64, count: Int, reply: @escaping (Data?) -> Void) {
        guard let d = self.doc(doc) else { return reply(nil) }
        reply(d.file.data(offset: Int(offset), count: min(count, 1 << 20)))
    }

    func textStatus(_ doc: Int, reply: @escaping (Int, Int, Int64, Bool) -> Void) {
        guard let d = self.doc(doc) else { return reply(0, 0, 0, true) }
        let s = d.text.status()
        reply(s.rows, s.lines, Int64(s.indexed), s.done)
    }

    func textRows(_ doc: Int, start: Int, count: Int, reply: @escaping ([String], [Int], Data) -> Void) {
        guard let d = self.doc(doc) else { return reply([], [], Data()) }
        work.async {
            let r = d.text.rows(start: start, count: min(count, 50_000))
            reply(r.rows, r.lines, r.spans.withUnsafeBufferPointer { Data(buffer: $0) })
        }
    }

    func find(_ doc: Int, needle: Data, from: Int64, backwards: Bool, raw: Bool,
              reply: @escaping (Int64, Int, Int, Int) -> Void) {
        guard let d = self.doc(doc) else { return reply(-1, 0, 0, 0) }
        work.async {
            if let m = d.find([UInt8](needle), from: Int(from), backwards: backwards, raw: raw) {
                reply(Int64(m.offset), m.row, m.column, m.length)
            } else {
                reply(-1, 0, 0, 0)
            }
        }
    }

    func image(_ doc: Int, maxPixel: Int, reply: @escaping (Data?, Int, Int, Int) -> Void) {
        guard let d = self.doc(doc) else { return reply(nil, 0, 0, 0) }
        work.async {
            guard let b = d.image(maxPixel: maxPixel) else { return reply(nil, 0, 0, 0) }
            reply(b.data, b.width, b.height, b.bytesPerRow)
        }
    }

    func pdfPage(_ doc: Int, page: Int, pixelWidth: Int, reply: @escaping (Data?, Int, Int, Int) -> Void) {
        guard let d = self.doc(doc) else { return reply(nil, 0, 0, 0) }
        work.async {
            guard let b = d.pdfPage(page, pixelWidth: pixelWidth) else { return reply(nil, 0, 0, 0) }
            reply(b.data, b.width, b.height, b.bytesPerRow)
        }
    }

    func pdfText(_ doc: Int, page: Int, reply: @escaping (String?, Data?) -> Void) {
        guard let d = self.doc(doc) else { return reply(nil, nil) }
        work.async {
            guard let t = d.pdfText(page) else { return reply(nil, nil) }
            reply(t.string, t.rects.withUnsafeBufferPointer { Data(buffer: $0) })
        }
    }

    func pdfFind(_ doc: Int, query: String, page: Int, index: Int, backwards: Bool,
                 reply: @escaping (Int, Int, Int) -> Void) {
        guard let d = self.doc(doc) else { return reply(-1, 0, 0) }
        work.async {
            if let m = d.pdfFind(query, page: page, index: index, backwards: backwards) {
                reply(m.page, m.index, m.length)
            } else {
                reply(-1, 0, 0)
            }
        }
    }

    func archive(_ doc: Int, reply: @escaping (Data?) -> Void) {
        guard let d = self.doc(doc) else { return reply(nil) }
        work.async { reply(try? JSONEncoder().encode(d.archiveEntries())) }
    }

    func tableInfo(_ doc: Int, reply: @escaping (Data?) -> Void) {
        guard let d = self.doc(doc) else { return reply(nil) }
        work.async { reply(d.tableInfo().flatMap { try? JSONEncoder().encode($0) }) }
    }

    func tableRows(_ doc: Int, sheet: Int, start: Int, count: Int, reply: @escaping (Data?) -> Void) {
        guard let d = self.doc(doc) else { return reply(nil) }
        work.async { reply(try? JSONEncoder().encode(d.tableRows(sheet: sheet, start: start, count: min(count, 20_000)))) }
    }

    func tableFind(_ doc: Int, sheet: Int, query: String, row: Int, column: Int, backwards: Bool,
                   reply: @escaping (Int, Int) -> Void) {
        guard let d = self.doc(doc) else { return reply(-1, 0) }
        work.async {
            let m = d.tableFind(sheet: sheet, query: query, row: row, column: column, backwards: backwards)
            reply(m?.row ?? -1, m?.column ?? 0)
        }
    }

    func jsonNodes(_ doc: Int, parent: Int, skip: Int, count: Int, reply: @escaping (Int, Data?) -> Void) {
        guard let d = self.doc(doc) else { return reply(-1, nil) }
        work.async {
            guard let r = d.jsonNodes(parent: parent, skip: skip, count: count) else { return reply(-1, nil) }
            reply(r.total, try? JSONEncoder().encode(r.items))
        }
    }

    func mediaOpen(_ doc: Int, reply: @escaping (Bool, Double, Int, Int, Int) -> Void) {
        guard let player = self.doc(doc)?.media() else { return reply(false, 0, 0, 0, 0) }
        player.load { ok in reply(ok, player.duration, player.width, player.height, player.rotation) }
    }

    func mediaControl(_ doc: Int, play: Bool, seek: Double, reply: @escaping () -> Void) {
        if let player = self.doc(doc)?.media() {
            if seek >= 0 { player.seek(to: seek) }
            player.setPlaying(play)
        }
        reply()
    }

    func mediaFrame(_ doc: Int, reply: @escaping (IOSurface?, Double, Bool, Bool) -> Void) {
        guard let f = self.doc(doc)?.media()?.frame() else { return reply(nil, 0, false, false) }
        reply(f.surface, f.time, f.playing, f.ended)
    }

    func richText(_ doc: Int, reply: @escaping (Data?) -> Void) {
        guard let d = self.doc(doc) else { return reply(nil) }
        work.async { reply(d.richText().flatMap { try? JSONEncoder().encode($0) }) }
    }

    func media(_ doc: Int, path: String, maxPixel: Int, reply: @escaping (Data?, Int, Int, Int) -> Void) {
        guard let d = self.doc(doc) else { return reply(nil, 0, 0, 0) }
        work.async {
            guard let b = d.media(path, maxPixel: maxPixel) else { return reply(nil, 0, 0, 0) }
            reply(b.data, b.width, b.height, b.bytesPerRow)
        }
    }

    func openCount(reply: @escaping (Int) -> Void) {
        lock.lock()
        let n = docs.count
        lock.unlock()
        reply(n)
    }

    func probeSandbox(reply: @escaping ([String: Bool]) -> Void) {
        reply(SandboxProbe.run())
    }
}

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let session = Session()
        connection.exportedInterface = NSXPCInterface(with: RendererXPC.self)
        connection.exportedObject = session
        connection.invalidationHandler = { session.closeAll() }
        connection.resume()
        return true
    }
}

let delegate = ListenerDelegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
