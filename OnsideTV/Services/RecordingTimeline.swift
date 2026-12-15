import Foundation

/// Gives a recording one clock that runs from start to finish.
///
/// A recording is the broadcast's own data, timestamps included, and those can
/// jump: channels restart their clock at an ad break, and a reconnect can skip
/// ahead. VLC finds its place in a file by that clock, so after a jump it had
/// no way to reach anything: the bar moved and the picture went back to the
/// same spot. This renumbers the timestamps so each stretch carries on where
/// the one before it ended. Only those few bytes change, in place; the picture
/// and sound aren't touched.
nonisolated enum RecordingTimeline {
    private static let packet = 188
    private static let second: Int64 = 90_000
    private static let wrap: Int64 = 1 << 33
    /// Further than this from the stretch it's in, a timestamp is a new one.
    /// Sound and picture are interleaved well within it.
    private static let reach: Int64 = 5 * second

    /// Off the main thread. True if the file had jumps and was repaired. Safe
    /// to cut short and to run again: whatever is left is just another jump.
    static func repair(file: URL) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            guard walk(file, writing: false) else { return false }
            return walk(file, writing: true)
        }.value
    }

    /// A stretch of one clock: `shift` takes its timestamps to the new one.
    private struct Stretch {
        var shift: Int64
        /// Its latest timestamp as recorded, and where in the file that was.
        var latest: Int64
        var offset: Int

        /// How far `time` is from it, the short way around the 33-bit clock.
        func distance(_ time: Int64) -> Int64 {
            let d = (time - latest) & (wrap - 1)
            return d > wrap / 2 ? d - wrap : d
        }
        func holds(_ time: Int64) -> Bool { abs(distance(time)) < reach }
    }

    /// Goes through the file once. Reading only, it answers whether there is
    /// anything to repair; writing, it repairs.
    private static func walk(_ file: URL, writing: Bool) -> Bool {
        guard let handle = writing ? try? FileHandle(forUpdating: file) : try? FileHandle(forReadingFrom: file)
        else { return false }
        defer { try? handle.close() }

        var current: Stretch?
        var previous: Stretch?
        // The newest time given out. The start is a second in, leaving room
        // for the clock reference, which runs a little behind the picture.
        var newest = second
        var jumped = false

        /// The new time for one read at `offset` in the file.
        func shift(for time: Int64, at offset: Int) -> Int64 {
            guard var now = current else {
                current = Stretch(shift: second - time, latest: time, offset: offset)
                return second - time
            }
            if now.holds(time) {
                let ahead = now.distance(time)
                if ahead > 0 {
                    if time < now.latest {
                        // Past the top of the clock and back to zero.
                        now.shift += wrap
                        jumped = true
                    }
                    now.latest = time
                    newest = max(newest, time + now.shift)
                }
                now.offset = offset
                current = now
                // Just before the top, seen just after it.
                return ahead < 0 && time > now.latest ? now.shift - wrap : now.shift
            }
            // The last of the sound from before the jump, after the picture
            // has already moved on.
            if let before = previous, offset - before.offset < 8 << 20, before.holds(time) { return before.shift }
            jumped = true
            previous = now
            current = Stretch(shift: newest + second / 25 - time, latest: time, offset: offset)
            newest += second / 25
            return newest - time
        }

        let chunk = packet * 22_000
        var position = 0
        while !Task.isCancelled {
            let finished: Bool? = autoreleasepool {
                guard (try? handle.seek(toOffset: UInt64(position))) != nil,
                      var data = try? handle.read(upToCount: chunk), data.count >= packet else { return true }
                let count = data.count
                var used = 0
                var touched = false
                data.withUnsafeMutableBytes { raw in
                    guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    var i = 0
                    while i + packet <= count {
                        guard p[i] == 0x47, i + packet >= count || p[i + packet] == 0x47 else { i += 1; continue }
                        if rewrite(p + i, at: position + i, writing: writing, shift: shift) { touched = true }
                        i += packet
                    }
                    used = i
                }
                if touched, writing {
                    guard (try? handle.seek(toOffset: UInt64(position))) != nil,
                          (try? handle.write(contentsOf: data)) != nil else { return nil }
                }
                position += max(used, 1)
                return count < chunk
            }
            guard let finished else { return false }
            if !writing, jumped { return true }
            if finished { break }
        }
        if writing { try? handle.synchronize() }
        return jumped
    }

    /// One packet's timestamps: the clock reference, and the picture or
    /// sound's own when one starts in it.
    private static func rewrite(_ p: UnsafeMutablePointer<UInt8>, at offset: Int, writing: Bool,
                                shift: (Int64, Int) -> Int64) -> Bool {
        guard p[1] & 0x80 == 0 else { return false }
        let hasAdaptation = p[3] & 0x20 != 0
        var body = 4
        var clock: Int?
        if hasAdaptation {
            let length = Int(p[4])
            if length >= 7, p[5] & 0x10 != 0 { clock = 6 }
            body += 1 + length
        }
        var changed = false
        // The stream's own time first: it is the better judge of a jump.
        if p[1] & 0x40 != 0, p[3] & 0x10 != 0, body + 14 <= packet,
           p[body] == 0, p[body + 1] == 0, p[body + 2] == 1, isMedia(p[body + 3]), p[body + 7] & 0x80 != 0 {
            let presented = body + 9
            let hasDecode = p[body + 7] & 0x40 != 0 && body + 19 <= packet
            let judge = hasDecode ? body + 14 : presented
            let by = shift(stamp(p + judge), offset)
            if writing {
                setStamp(p + presented, stamp(p + presented) + by)
                if hasDecode { setStamp(p + judge, stamp(p + judge) + by) }
            }
            changed = true
        }
        if let clock {
            let c = p + clock
            let time = Int64(c[0]) << 25 | Int64(c[1]) << 17 | Int64(c[2]) << 9 | Int64(c[3]) << 1 | Int64(c[4]) >> 7
            let new = (time + shift(time, offset)) & (wrap - 1)
            if writing {
                c[0] = UInt8(truncatingIfNeeded: new >> 25)
                c[1] = UInt8(truncatingIfNeeded: new >> 17)
                c[2] = UInt8(truncatingIfNeeded: new >> 9)
                c[3] = UInt8(truncatingIfNeeded: new >> 1)
                c[4] = UInt8(truncatingIfNeeded: (new & 1) << 7) | c[4] & 0x7F
            }
            changed = true
        }
        return changed
    }

    /// Sound, picture, and the private streams Dolby and subtitles come in.
    private static func isMedia(_ id: UInt8) -> Bool { (0xC0...0xEF).contains(id) || id == 0xBD || id == 0xFD }

    private static func stamp(_ t: UnsafeMutablePointer<UInt8>) -> Int64 {
        Int64(t[0] & 0x0E) << 29 | Int64(t[1]) << 22 | Int64(t[2] & 0xFE) << 14 | Int64(t[3]) << 7 | Int64(t[4]) >> 1
    }

    private static func setStamp(_ t: UnsafeMutablePointer<UInt8>, _ time: Int64) {
        let v = time & (wrap - 1)
        t[0] = t[0] & 0xF1 | UInt8(truncatingIfNeeded: (v >> 29) & 0x0E)
        t[1] = UInt8(truncatingIfNeeded: v >> 22)
        t[2] = UInt8(truncatingIfNeeded: (v >> 14) & 0xFE) | 1
        t[3] = UInt8(truncatingIfNeeded: v >> 7)
        t[4] = UInt8(truncatingIfNeeded: (v << 1) & 0xFE) | 1
    }
}
