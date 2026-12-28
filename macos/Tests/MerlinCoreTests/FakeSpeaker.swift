import CryptoKit
import Darwin
import Foundation
import os
@testable import MerlinCore

/// Minimal in-process emulation of the speaker firmware (a real TCP server on
/// 127.0.0.1), with the fault injection the recovery tests need.
@dynamicMemberLookup
final class FakeSpeaker: Sendable {
  typealias Cmd = WireProtocol.Cmd

  /// What the tests set and look at.
  struct State {
    fileprivate var listenFD: Int32 = -1
    fileprivate var uploadHeaders = 0
    fileprivate var pings = 0
    fileprivate var resetsPending = 0

    fileprivate(set) var files: [String: [UInt8]] = [:]
    fileprivate(set) var commands: [UInt8] = []
    fileprivate(set) var playlistUpdates: [String] = []
    fileprivate(set) var connections = 0
    fileprivate(set) var hours: [UInt8]?
    fileprivate(set) var wifi: (String, String)?
    fileprivate(set) var date: UInt32?

    /// Upload-header numbers (1-based, across connections) never answered.
    var silentUploads: Set<Int> = []
    /// Status code returned to every upload header instead of 0.
    var uploadRefusal: UInt8?
    /// Ping numbers (1-based) left unanswered (speaker not ready after reboot).
    var silentPings: Set<Int> = []
    /// After a silent upload, this many new connections are accepted then reset.
    var resetAfterDrop = 0
    var availableSpace: UInt32 = 1_000_000
    var totalSize: UInt32 = 8_000_000
    /// Files a playlist needs: applying it without them fails, as on the speaker.
    var required: Set<String> = []
  }

  private let state: OSAllocatedUnfairLock<State>
  let port: Int

  subscript<T: Sendable>(dynamicMember key: KeyPath<State, T> & Sendable) -> T { state.withLock { $0[keyPath: key] } }
  subscript<T: Sendable>(dynamicMember key: WritableKeyPath<State, T> & Sendable) -> T {
    get { state.withLock { $0[keyPath: key] } }
    set { state.withLock { $0[keyPath: key] = newValue } }
  }

  func put(_ name: String, _ data: [UInt8]) { state.withLock { $0.files[name] = data } }

  func remove(_ name: String) { state.withLock { $0.files[name] = nil } }

  func file(_ name: String) -> String? { self.files[name].map { String(decoding: $0, as: UTF8.self) } }

  init() {
    let listenFD = socket(AF_INET, SOCK_STREAM, 0)
    var one: Int32 = 1
    setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    listen(listenFD, 16)
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(listenFD, $0, &len) } }
    port = Int(UInt16(bigEndian: addr.sin_port))
    state = OSAllocatedUnfairLock(initialState: State(listenFD: listenFD))
    let t = Thread { [self] in serve() }
    t.start()
  }

  func stop() {
    let fd = state.withLock { state -> Int32 in
      defer { state.listenFD = -1 }
      return state.listenFD
    }
    if fd >= 0 { shutdown(fd, SHUT_RDWR); close(fd) }
  }

  private func serve() {
    while true {
      let fd = self.listenFD
      guard fd >= 0 else { return }
      let client = accept(fd, nil, nil)
      guard client >= 0 else { return }
      var one: Int32 = 1
      setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
      let reset: Bool = state.withLock {
        $0.connections += 1
        if $0.resetsPending > 0 { $0.resetsPending -= 1; return true }
        return false
      }
      if reset {
        var l = linger(l_onoff: 1, l_linger: 0) // close => RST
        setsockopt(client, SOL_SOCKET, SO_LINGER, &l, socklen_t(MemoryLayout<linger>.size))
        close(client)
        continue
      }
      handle(client)
      close(client)
    }
  }

  private struct PendingUpload { let name: String; let size: Int; let sha: [UInt8]; var data: [UInt8] }

  private func handle(_ sock: Int32) {
    let decoder = WireProtocol.Decoder()
    var pending: PendingUpload?
    var buf = [UInt8](repeating: 0, count: 65_536)
    while true {
      let n = read(sock, &buf, buf.count)
      if n <= 0 { return } // client gone
      decoder.append(buf[0..<n])
      while true {
        if var p = pending {
          p.data += decoder.take(p.size - p.data.count)
          pending = p
          guard p.data.count == p.size else { break }
          let ok = Array(SHA256.hash(data: p.data)) == p.sha
          if ok { put(p.name, p.data) }
          reply(sock, Cmd.uploadFile, [ok ? 1 : 4])
          pending = nil
          continue
        }
        guard let frame = decoder.nextFrame() else { break }
        let cmd = frame.cmd
        state.withLock { $0.commands.append(cmd) }
        pending = dispatch(sock, frame)
      }
    }
  }

  private func dispatch(_ sock: Int32, _ frame: WireProtocol.Frame) -> PendingUpload? {
    let p = frame.payload
    switch frame.cmd {
    case Cmd.ping:
      let n = state.withLock {
        $0.pings += 1; return $0.pings
      }
      if !self.silentPings.contains(n) { reply(sock, frame.cmd, []) }
    case Cmd.endSynchronization, Cmd.reset: reply(sock, frame.cmd, [])
    case Cmd.availableSpace: reply(sock, frame.cmd, le32(self.availableSpace))
    case Cmd.totalSize: reply(sock, frame.cmd, le32(self.totalSize))
    case Cmd.firmwareVersion: reply(sock, frame.cmd, [1, 4, 27, 0])
    case Cmd.batteryState: reply(sock, frame.cmd, [87, 1])
    case Cmd.macAddress: reply(sock, frame.cmd, [0xAA, 0xBB, 0xCC, 1, 2, 3])
    case Cmd.getDate: reply(sock, frame.cmd, le32(self.date ?? 0))
    case Cmd.setDate:
      state.withLock { $0.date = u32le(p, 0) }
      reply(sock, frame.cmd, [0])
    case Cmd.setEnablingHours:
      state.withLock { $0.hours = p }
      reply(sock, frame.cmd, [0])
    case Cmd.setWifi:
      let s = Int(p[1]), w = Int(p[2])
      state.withLock { $0.wifi = (String(decoding: p[3..<3 + s], as: UTF8.self), String(decoding: p[3 + s..<3 + s + w], as: UTF8.self)) }
      reply(sock, frame.cmd, [0])
    case Cmd.updatePlaylist:
      let name = String(decoding: p, as: UTF8.self)
      let exists = state.withLock {
        $0.playlistUpdates.append(name); return $0.files[name] != nil
      }
      let complete = state.withLock { state in state.required.allSatisfy { state.files[$0] != nil } }
      reply(sock, frame.cmd, [!exists ? 3 : complete ? 0 : 18]) // MUSIC_NOT_FOUND
    case Cmd.searchFile:
      let name = String(decoding: p.dropFirst(), as: UTF8.self)
      if let content = self.files[name] {
        let nb = Array(name.utf8)
        reply(sock, frame.cmd, [0, UInt8(nb.count)] + nb + le32(UInt32(content.count)) + Array(SHA256.hash(data: content)))
      } else {
        reply(sock, frame.cmd, [1])
      }
    case Cmd.uploadFile:
      let n = Int(p[0])
      let name = String(decoding: p[1..<1 + n], as: UTF8.self)
      let size = Int(u32le(p, 1 + n))
      let sha = Array(p[(5 + n)...])
      let header = state.withLock {
        $0.uploadHeaders += 1; return $0.uploadHeaders
      }
      if self.silentUploads.contains(header) { // never answer
        state.withLock { $0.resetsPending = $0.resetAfterDrop }
        return nil
      }
      if let refusal = self.uploadRefusal {
        reply(sock, frame.cmd, [refusal])
        return nil
      }
      if let existing = self.files[name], Array(SHA256.hash(data: existing)) == sha {
        reply(sock, frame.cmd, [1])
        return nil
      }
      reply(sock, frame.cmd, [0])
      return PendingUpload(name: name, size: size, sha: sha, data: [])
    default:
      reply(sock, Cmd.unknown, [0])
    }
    return nil
  }

  private func reply(_ sock: Int32, _ cmd: UInt8, _ payload: [UInt8]) {
    let frame = try! WireProtocol.encode(cmd, payload)
    _ = frame.withUnsafeBytes { write(sock, $0.baseAddress, $0.count) }
  }
}
