import AppCore
import SwiftUI

/// Board ⇄ list switch. Lives in the window title bar so it stays in the
/// same spot no matter which archive page is showing.
public struct ArchiveLayoutToggle: View {
    @ObservedObject var viewModel: ArchiveBrowserViewModel

    public init(viewModel: ArchiveBrowserViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        // One button that shows the layout you would switch TO.
        HubIconButton(
            systemImage: viewModel.page.isListLayout ? "rectangle.split.3x1" : "list.bullet",
            accessibilityLabel: viewModel.page.isListLayout ? "Show board" : "Show list",
            help: viewModel.page.isListLayout ? "Board" : "List",
            isEnabled: viewModel.page.isListLayout || !viewModel.songs.isEmpty
        ) {
            viewModel.setBrowseLayout(list: !viewModel.page.isListLayout)
        }
    }
}
