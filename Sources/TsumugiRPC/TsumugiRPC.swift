// stdio JSON-RPC worker bridge (SPEC_TUI.md section 4). Implementation lands
// with the TsumugiWorker executable; the wire contract lives in protocol/v1.

public enum TsumugiRPC {
    public static let protocolVersion = 1
    public static let coreSchemaVersion = 1
    public static let workerVersion = "0.1.0"
    public static let supportedLocales = ["ja-JP", "en-US"]
}
