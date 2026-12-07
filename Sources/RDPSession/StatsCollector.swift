import CFreeRDP
import Foundation

/// Display names for RDPGFX codec IDs ([MS-RDPEGFX] 2.2.2.2).
enum CodecLabel {
    static func label(forCodecID id: Int) -> String {
        switch id {
        case 0x0000: return "Uncompressed"
        case 0x0001: return "AV1"
        case 0x0003: return "RemoteFX"
        case 0x0008: return "ClearCodec"
        case 0x0009, 0x000D: return "Progressive"
        case 0x000A: return "Planar"
        case 0x000B: return "AVC420"
        case 0x000C: return "Alpha"
        case 0x000E: return "AVC444"
        case 0x000F: return "AVC444v2"
        case 0x0010: return "HEVC420"
        case 0x0011: return "HEVC444"
        default: return String(format: "Codec 0x%04X", id)
        }
    }

    /// The codec that carried the most surface commands since the previous sample, or nil
    /// when nothing arrived. `previous` and `current` are per-codec-ID command counts.
    static func dominantCodec(previous: [UInt64], current: [UInt64]) -> Int? {
        var best: (id: Int, delta: UInt64)?
        for (id, count) in current.enumerated() {
            let before = id < previous.count ? previous[id] : 0
            let delta = count >= before ? count - before : count
            guard delta > 0 else { continue }
            if best == nil || delta > best!.delta { best = (id, delta) }
        }
        return best?.id
    }
}

/// Reads FreeRDP's own counters once per interval on the session thread.
final class StatsCollector {
    private let codecBase: Int?
    private let codecCount: Int
    private let rttAverageIndex: Int?
    private let framesDecodedIndex: Int?

    private var previousCodecCounts: [UInt64] = []
    private var previousBytesIn: UInt64 = 0
    private var previousTime: TimeInterval = 0
    private var currentCodec: String?

    init() {
        var names: [String: Int] = [:]
        let count = freerdp_client_stats_max_index()
        for index in 0..<count {
            if let name = freerdp_client_stats_name_for_index(index) {
                let key = String(cString: name)
                if names[key] == nil { names[key] = index }
            }
        }
        // Per-codec command counts follow GFX_CAPS_VERSION, indexed by codec ID.
        codecBase = names["GFX_CAPS_VERSION"].map { $0 + 1 }
        codecCount = Int(RDPGFX_CODECID_MAX.rawValue)
        rttAverageIndex = names["NETWORK_RTT_AVERAGE_MS"]
        framesDecodedIndex = names["RDPGFX_FRAMES_DECODED"]
    }

    /// Starts a new measurement (after connecting or reconnecting).
    func reset(context: UnsafeMutablePointer<rdpContext>) {
        previousCodecCounts = codecCounts(context)
        previousBytesIn = networkTotals(context).received
        previousTime = ProcessInfo.processInfo.systemUptime
    }

    func sample(context: UnsafeMutablePointer<rdpContext>, framesDelivered: Int, desktopWidth: Int, desktopHeight: Int,
                droppedInputEvents: Int) -> SessionStats {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = max(now - previousTime, 0.001)
        previousTime = now

        let hasGFX = context.pointee.gdi?.pointee.gfx != nil
        let counts = codecCounts(context)
        if hasGFX {
            if let id = CodecLabel.dominantCodec(previous: previousCodecCounts, current: counts) {
                currentCodec = CodecLabel.label(forCodecID: id)
            }
        } else if context.pointee.gdi != nil {
            currentCodec = "Bitmap"
        }
        previousCodecCounts = counts

        let totals = networkTotals(context)
        let inbound = totals.received >= previousBytesIn ? Double(totals.received - previousBytesIn) / elapsed : 0
        previousBytesIn = totals.received

        var rtt: Int?
        var rttSource: RTTSource?
        if let index = rttAverageIndex, case let value = freerdp_client_stats_value_for_index(context, index), value > 0 {
            rtt = Int(value)
            rttSource = .autodetect
        } else {
            let tcp = rm_client_tcp_rtt_ms(context)
            if tcp > 0 {
                rtt = Int(tcp)
                rttSource = .tcp
            }
        }

        let framesDecoded = framesDecodedIndex.map { freerdp_client_stats_value_for_index(context, $0) } ?? 0

        return SessionStats(rttMilliseconds: rtt, rttSource: rttSource,
                            framesPerSecond: Double(framesDelivered) / elapsed, codec: currentCodec,
                            desktopWidth: desktopWidth, desktopHeight: desktopHeight, transport: transport(context),
                            bytesReceived: totals.received, bytesSent: totals.sent, inboundBytesPerSecond: inbound,
                            framesDecoded: framesDecoded, droppedInputEvents: droppedInputEvents,
                            audioBytesPlayed: rm_client_audio_bytes_played(context))
    }

    private func codecCounts(_ context: UnsafeMutablePointer<rdpContext>) -> [UInt64] {
        guard let base = codecBase, context.pointee.gdi?.pointee.gfx != nil else { return [] }
        return (0..<codecCount).map { freerdp_client_stats_value_for_index(context, base + $0) }
    }

    private func networkTotals(_ context: UnsafeMutablePointer<rdpContext>) -> (received: UInt64, sent: UInt64) {
        var received: UInt64 = 0
        var sent: UInt64 = 0
        var packetsIn: UInt64 = 0
        var packetsOut: UInt64 = 0
        guard let rdp = context.pointee.rdp,
              freerdp_get_stats(rdp, &received, &sent, &packetsIn, &packetsOut)
        else { return (0, 0) }
        return (received, sent)
    }

    private func transport(_ context: UnsafeMutablePointer<rdpContext>) -> SessionTransport {
        let ready = FREERDP_MULTITRANSPORT_TUNNEL_READY
        if freerdp_multitransport_get_tunnel_state(context, UInt32(TUNNELTYPE_UDPFECR)) == ready
            || freerdp_multitransport_get_tunnel_state(context, UInt32(TUNNELTYPE_UDPFECL)) == ready {
            return .udp
        }
        return .tcp
    }
}
