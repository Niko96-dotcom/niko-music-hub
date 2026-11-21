import AppCore
import NikoMusicCore
import SwiftUI

/// Manage the collaborator address book from the archive “more” panel.
struct ArchiveCollaboratorAddressBookView: View {
    /// Actions only; the list comes from the address book.
    let viewModel: ArchiveLibraryStore
    @ObservedObject private var addressBook: ArchiveAddressBookModel
    @State private var newName = ""

    init(viewModel: ArchiveLibraryStore) {
        self.viewModel = viewModel
        _addressBook = ObservedObject(wrappedValue: viewModel.addressBook)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Collaborators")
                .font(HubDesignSystem.Typography.caption().weight(.semibold))
                .foregroundStyle(HubDesignSystem.Palette.textSecondary)

            if addressBook.collaborators.isEmpty {
                Text("No collaborators yet.")
                    .font(HubDesignSystem.Typography.micro())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
            } else {
                ForEach(addressBook.collaborators) { collaborator in
                    HStack(spacing: 6) {
                        Text(collaborator.displayName)
                            .font(HubDesignSystem.Typography.micro())
                        Spacer(minLength: 0)
                        HubLabeledButton(icon: "trash", label: "Remove", style: .ghost, role: .destructive) {
                            addressBook.requestRemoval(collaborator)
                        }
                    }
                }
            }

            CollaboratorAddRow(draftName: $newName) { name in
                addressBook.add(name: name) != nil
            }
        }
        .padding(8)
        .alert(
            "Remove this name?",
            isPresented: Binding(
                get: { addressBook.pendingCollaboratorRemoval != nil },
                set: { if !$0 { addressBook.cancelRemoval() } }
            )
        ) {
            Button("Cancel", role: .cancel) { addressBook.cancelRemoval() }
                .keyboardShortcut(.defaultAction)
            Button("Remove", role: .destructive) { viewModel.confirmRemoveCollaborator() }
        } message: {
            Text(collaboratorRemovalMessage)
        }
    }

    private var collaboratorRemovalMessage: String {
        let name = addressBook.pendingCollaboratorRemoval?.displayName ?? ""
        return "Removes “\(name)” from the address book. Songs that used this name keep their other metadata. Music files are not changed."
    }
}

/// Shared name field + add control for the collaborator address book.
struct CollaboratorAddRow: View {
    @Binding var draftName: String
    var placeholder: String = "Add name"
    var fieldFont: Font = HubDesignSystem.Typography.caption()
    var onAdd: (String) -> Bool

    private var trimmedName: String {
        draftName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        HStack(spacing: 6) {
            TextField(placeholder, text: $draftName)
                .textFieldStyle(.roundedBorder)
                .font(fieldFont)
            HubIconButton(
                systemImage: "person.badge.plus",
                accessibilityLabel: "Add collaborator",
                help: "Add collaborator to address book",
                isEnabled: !trimmedName.isEmpty
            ) {
                if onAdd(trimmedName) {
                    draftName = ""
                }
            }
        }
    }
}
