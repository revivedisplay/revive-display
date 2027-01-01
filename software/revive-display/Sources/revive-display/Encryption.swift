// What the user sees of the encryption (docs/plan-encryption.md): the line under the iMac's name in the menu, the question
// when an iMac's key has changed, and the choice to forget a saved key. The decisions are in SecureLinks (ReviveStream).
//
// The words are for people, in plain sentences. "Not encrypted" is never a block for an older iMac: the Mac connects as
// before and says so (Mike, 2026-12-24: no deadline, old and new copies connect in both directions).
import AppKit
import ReviveStream

extension SecureLinks.Notice {
    /// The line in the menu.
    func menuText(imac: String) -> String {
        switch self {
        case .encrypted: return L("Encrypted")
        case .plainOldIMac: return L("Not encrypted. Please update the iMac.")
        case .plainNotAnswering: return L("Not encrypted. %@ did not accept an encrypted connection.", imac)
        case .blockedNotEncrypted: return L("Not connected. %@ used encryption before, and this Mac does not connect without it.", imac)
        case .keyChanged: return L("Not connected. The key of %@ has changed.", imac)
        }
    }
}

enum EncryptionUI {
    /// The keys that were already asked about in this run (one question each, however often the Mac tries again).
    private static var asked = Set<String>()

    /// "<iMac> has a different key than before": trust the new key? (main thread)
    static func trustNewKey(imac: String, saved: String, offered: String) -> Bool {
        guard asked.insert(offered).inserted else { return false }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
        a.messageText = L("%@ has a different key than before", imac)
        a.informativeText = L("This happens when the iMac was installed again. It can also mean another computer is pretending to be %@. This Mac did not connect.", imac)
            + "\n\n" + L("Saved key: %@. New key: %@.", saved, offered)
        a.addButton(withTitle: L("Don't Connect"))
        a.addButton(withTitle: L("Trust the New Key"))
        return a.runModal() == .alertSecondButtonReturn
    }

    /// "Forget the saved key of <iMac>?" (main thread)
    static func confirmForget(imac: String) -> Bool {
        ReviveDialogs.confirm(L("Forget the saved key of %@?", imac),
                              L("The next connection saves the key that %@ shows then. Do this after the iMac was installed again.", imac),
                              ok: L("Forget"))
    }

    /// A question may be asked again after the owner chose to forget the key.
    static func askAgain() { asked.removeAll() }
}
