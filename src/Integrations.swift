import AppKit
import Carbon.HIToolbox
import Foundation
import Network

final class HotkeyManager {
    var onPress: (HotkeyAction) -> Void = { _ in }
    private var refs: [EventHotKeyRef] = []

    init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let err = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &id
            )
            guard err == noErr else { return err }
            let mgr = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            if let a = HotkeyAction.allCases.first(where: { $0.carbonID == id.id }) { mgr.onPress(a) }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
    }

    func register(_ hotkeys: [HotkeyAction: Hotkey]) -> Set<HotkeyAction> {
        unregisterAll()
        var failed: Set<HotkeyAction> = []
        for action in HotkeyAction.allCases {
            guard let hk = hotkeys[action] else { continue }
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: 0x7770_484B, id: action.carbonID) // 'wpHK'
            if RegisterEventHotKey(hk.keyCode, hk.modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr,
               let ref {
                refs.append(ref)
            } else {
                failed.insert(action)
            }
        }
        return failed
    }

    func unregisterAll() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
    }
}

final class HTTPServer {
    private var listener: NWListener?
    private var gen = 0
    private var activePort: UInt16?
    var onState: (HTTPState) -> Void = { _ in }
    var onRequest: (String, Bool) -> Void = { _, _ in }

    func start(port: UInt16) {
        guard activePort != port else { return }
        activePort = port
        gen += 1
        let myGen = gen
        let old = listener
        listener = nil
        let launch = { [weak self] in
            guard let self, self.gen == myGen else { return }
            let listener: NWListener
            do {
                listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
            } catch {
                fputs("wp: http: \(error)\n", stderr)
                self.onState(.failed(Self.describe(error)))
                return
            }
            listener.stateUpdateHandler = { [weak self, weak listener] st in
                DispatchQueue.main.async {
                    guard let self, let listener, self.listener === listener else { return }
                    if case .ready = st {
                        fputs("wp: http listening on :\(port)\n", stderr)
                        self.onState(.listening(port))
                    } else if case .failed(let e) = st {
                        fputs("wp: http: \(e)\n", stderr)
                        self.onState(.failed(Self.describe(e)))
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                conn.start(queue: .global(qos: .background))
                conn.receive(minimumIncompleteLength: 1, maximumLength: 2048) { data, _, _, err in
                    guard let self, let data, err == nil else {
                        conn.cancel()
                        return
                    }
                    let raw = (String(data: data, encoding: .utf8)?.components(separatedBy: "\r\n").first ?? "")
                        .components(separatedBy: " ").dropFirst().first ?? ""
                    let parts = raw.components(separatedBy: "?")
                    let path = parts[0]
                    let ok = ["/next", "/prev", "/blur", "/auto-cycle"].contains(path)
                    if ok {
                        let cur = parts.count > 1 && parts[1].contains("current_display=true")
                        DispatchQueue.main.async { self.onRequest(path, cur) }
                    }
                    let (st, body) = ok
                        ? ("200 OK", "\(path.dropFirst())\n")
                        : ("404 Not Found", "endpoints: /next /prev /blur /auto-cycle\n")
                    let msg = "HTTP/1.1 \(st)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    conn.send(content: Data(msg.utf8), completion: .contentProcessed { _ in conn.cancel() })
                }
            }
            self.listener = listener
            listener.start(queue: .global(qos: .background))
        }
        if let old {
            old.stateUpdateHandler = { if case .cancelled = $0 { DispatchQueue.main.async(execute: launch) } }
            old.cancel()
        } else {
            launch()
        }
    }

    func stop() {
        activePort = nil
        gen += 1
        listener?.cancel()
        listener = nil
        onState(.stopped)
    }

    private static func describe(_ error: Error) -> String {
        if case .posix(let c) = error as? NWError { return String(cString: strerror(c.rawValue)) }
        return error.localizedDescription
    }
}

func isDesktopClick(at loc: NSPoint) -> Bool {
    guard let h = NSScreen.screens.first?.frame.height,
          let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return true }
    let pt = CGPoint(x: loc.x, y: h - loc.y)
    return !list.contains {
        ($0[kCGWindowLayer as String] as? Int) == 0 && ($0[kCGWindowBounds as String] as? [String: CGFloat]).map {
            CGRect(x: $0["X"] ?? 0, y: $0["Y"] ?? 0, width: $0["Width"] ?? 0, height: $0["Height"] ?? 0).contains(pt)
        } == true
    }
}
