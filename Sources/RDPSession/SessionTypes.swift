import CoreGraphics
import Foundation
import InputEngine
import IOSurface

/// Lifecycle of one session.
public enum SessionState: Equatable {
    case idle
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case disconnected(reason: String?)
    case failed(String)
}

/// How the server certificate is checked.
public enum CertificatePolicy: Equatable {
    /// Trust on first use against the known-hosts store; refuse a changed certificate.
    case trustOnFirstUse
    /// Accept any certificate for this session without remembering it. For automated tests
    /// against hosts whose certificates must not be persisted; never use it for user sessions.
    case acceptWithoutStoring
}

/// Everything needed to open one session.
public struct SessionConfiguration: Equatable {
    public var host: String
    public var port: Int
    public var username: String
    public var domain: String?
    public var password: String
    /// Pixel size of the view and its backing scale factor.
    public var width: Int
    public var height: Int
    public var scaleFactor: Double
    public var clipboard: Bool
    public var audio: Bool
    public var dynamicResolution: Bool
    public var udp: Bool
    public var inputMode: KeyboardInputMode
    /// View-only sessions never send input (every event is dropped and counted), load no
    /// clipboard or audio channel, keep the connect-time resolution, connect once without
    /// retries or auto-reconnect, and only ever disconnect (never log off).
    public var viewOnly: Bool
    public var certificatePolicy: CertificatePolicy

    public init(host: String, port: Int = 3389, username: String, domain: String? = nil, password: String,
                width: Int, height: Int, scaleFactor: Double = 1,
                clipboard: Bool = true, audio: Bool = true, dynamicResolution: Bool = true, udp: Bool = false,
                inputMode: KeyboardInputMode = .auto, viewOnly: Bool = false,
                certificatePolicy: CertificatePolicy = .trustOnFirstUse) {
        self.host = host
        self.port = port
        self.username = username
        self.domain = domain
        self.password = password
        self.width = width
        self.height = height
        self.scaleFactor = scaleFactor
        self.clipboard = clipboard
        self.audio = audio
        self.dynamicResolution = dynamicResolution
        self.udp = udp
        self.inputMode = inputMode
        self.viewOnly = viewOnly
        self.certificatePolicy = certificatePolicy
    }
}

extension SessionConfiguration: CustomStringConvertible, CustomDebugStringConvertible {
    /// Never includes the host, the user name or the password, so a configuration can not
    /// leak them into a log by accident.
    public var description: String {
        "SessionConfiguration(\(width)x\(height)@\(scaleFactor)x, clipboard: \(clipboard), audio: \(audio), "
            + "dynamicResolution: \(dynamicResolution), udp: \(udp), viewOnly: \(viewOnly))"
    }

    public var debugDescription: String { description }
}

/// Transport carrying the graphics.
public enum SessionTransport: String, Equatable {
    case tcp = "TCP"
    case udp = "UDP"
}

/// Where the round-trip time comes from.
public enum RTTSource: String, Equatable {
    /// The server's network auto-detection result.
    case autodetect
    /// The kernel's smoothed RTT of the TCP connection.
    case tcp
}

/// Periodic session statistics (about once per second while connected).
public struct SessionStats: Equatable {
    public var rttMilliseconds: Int?
    public var rttSource: RTTSource?
    /// Frames delivered to the delegate per second.
    public var framesPerSecond: Double
    /// Codec of the most recent graphics updates: AVC444, AVC444v2, AVC420, RemoteFX,
    /// Progressive, Planar, ClearCodec, Uncompressed, or "Bitmap" without the GFX pipeline.
    public var codec: String?
    public var desktopWidth: Int
    public var desktopHeight: Int
    public var transport: SessionTransport
    /// Network totals since the connection started.
    public var bytesReceived: UInt64
    public var bytesSent: UInt64
    /// Inbound rate over the last interval, for measuring hidden-tab traffic.
    public var inboundBytesPerSecond: Double
    /// GFX frames decoded since the connection started.
    public var framesDecoded: UInt64
    /// Input events refused by a view-only session.
    public var droppedInputEvents: Int
    /// PCM bytes handed to the audio output.
    public var audioBytesPlayed: UInt64

    public init(rttMilliseconds: Int? = nil, rttSource: RTTSource? = nil, framesPerSecond: Double = 0, codec: String? = nil,
                desktopWidth: Int = 0, desktopHeight: Int = 0, transport: SessionTransport = .tcp,
                bytesReceived: UInt64 = 0, bytesSent: UInt64 = 0, inboundBytesPerSecond: Double = 0,
                framesDecoded: UInt64 = 0, droppedInputEvents: Int = 0, audioBytesPlayed: UInt64 = 0) {
        self.rttMilliseconds = rttMilliseconds
        self.rttSource = rttSource
        self.framesPerSecond = framesPerSecond
        self.codec = codec
        self.desktopWidth = desktopWidth
        self.desktopHeight = desktopHeight
        self.transport = transport
        self.bytesReceived = bytesReceived
        self.bytesSent = bytesSent
        self.inboundBytesPerSecond = inboundBytesPerSecond
        self.framesDecoded = framesDecoded
        self.droppedInputEvents = droppedInputEvents
        self.audioBytesPlayed = audioBytesPlayed
    }
}

/// Session events. Every method is called on the main queue.
public protocol RDPSessionDelegate: AnyObject {
    func session(_ s: RDPSessionController, didChangeState state: SessionState)
    /// The framebuffer changed in `dirty` (remote pixels, top-left origin). A new surface
    /// object means the desktop was resized; `dirty` then covers all of it.
    func session(_ s: RDPSessionController, didUpdateFrame frame: IOSurfaceRef, dirty: CGRect)
    /// A new remote cursor. `nil` means the system arrow; a fully transparent image means
    /// the remote hid the cursor.
    func session(_ s: RDPSessionController, didUpdateCursor image: CGImage?, hotspot: CGPoint)
    func session(_ s: RDPSessionController, didUpdateStats stats: SessionStats)
    /// The server certificate was checked (optional).
    func session(_ s: RDPSessionController, didVerifyCertificate certificate: CertificateInfo, trust: CertificateTrust)
}

public extension RDPSessionDelegate {
    func session(_ s: RDPSessionController, didVerifyCertificate certificate: CertificateInfo, trust: CertificateTrust) {}
}
