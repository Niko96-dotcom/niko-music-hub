import SwiftUI

/// Sidebar-only disclosure expansion (not archive domain state).
@MainActor
final class ArchiveSidebarUIState: ObservableObject {
    @Published var morePanelExpanded = false
    @Published var vaultRowExpanded = false
    @Published var collaboratorsRowExpanded = false
}
