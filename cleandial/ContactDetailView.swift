import Contacts
import ContactsUI
import SwiftUI

struct ContactDetailView: UIViewControllerRepresentable {
  let contact: CNContact
  @Environment(\.dismiss) private var dismiss

  func makeCoordinator() -> Coordinator {
    Coordinator(self)
  }

  func makeUIViewController(context: Context) -> UINavigationController {
    let hydratedContact = ContactStoreService.shared.fetchContactForDetailView(from: contact)
    let vc = CNContactViewController(for: hydratedContact)
    vc.contactStore = CNContactStore()
    vc.allowsEditing = true
    vc.delegate = context.coordinator
    context.coordinator.observeEditingState(of: vc)

    let nav = UINavigationController(rootViewController: vc)
    return nav
  }

  func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {
    context.coordinator.parent = self
  }

  final class Coordinator: NSObject, CNContactViewControllerDelegate {
    var parent: ContactDetailView
    private var editingObservation: NSKeyValueObservation?

    init(_ parent: ContactDetailView) {
      self.parent = parent
    }

    func observeEditingState(of viewController: CNContactViewController) {
      updateCloseButton(for: viewController)
      editingObservation = viewController.observe(\.isEditing, options: [.initial, .new]) {
        [weak self] vc, _ in
        DispatchQueue.main.async {
          self?.updateCloseButton(for: vc)
        }
      }
    }

    private func updateCloseButton(for viewController: CNContactViewController) {
      if !viewController.isEditing {
        viewController.navigationItem.leftBarButtonItem = UIBarButtonItem(
          barButtonSystemItem: .done,
          target: self,
          action: #selector(closeTapped)
        )
      }
    }

    @objc private func closeTapped() {
      parent.dismiss()
    }

    func contactViewController(
      _ viewController: CNContactViewController,
      didCompleteWith contact: CNContact?
    ) {
      parent.dismiss()
    }
  }
}
