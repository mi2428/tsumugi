// Composition root entry points. Consumers (including TsumugiDevHarness and
// future frontends) build sessions through here; concrete Apple adapters are
// wired by the native factory once the Phase 0 research pins their APIs.

import TsumugiCore

public enum TsumugiFactory {
    /// Assemble a session from explicit components (fakes in tests, native
    /// adapters from the factory below in production).
    public static func makeSession(
        components: SessionComponents, configuration: SessionConfiguration
    ) -> Session {
        Session(components: components, configuration: configuration)
    }
}
