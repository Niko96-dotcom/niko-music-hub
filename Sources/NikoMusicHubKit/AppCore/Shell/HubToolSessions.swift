/// Each tool's view model, built on the tool's first visit and kept for the app's life. A pane
/// built again (a reopened main window) gets the same model, so queued files, a running
/// download or a tap run survive. The composition owns it; the shell's view switch asks it.
@MainActor
public final class HubToolSessions {
    private var models: [HubTool: AnyObject] = [:]

    nonisolated public init() {}

    /// The tool's model; `make` runs only the first time.
    public func model<Model: AnyObject>(for tool: HubTool, make: () -> Model) -> Model {
        if let model = models[tool] as? Model { return model }
        let model = make()
        models[tool] = model
        return model
    }
}
