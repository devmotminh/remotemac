import CFreeRDP

/// The linked FreeRDP library version, for About boxes and diagnostics.
public enum FreeRDPVersion {
    public static var string: String { String(cString: freerdp_get_version_string()) }
}
